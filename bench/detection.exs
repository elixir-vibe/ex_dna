# Use a fresh VM per sample; peak RSS includes Credo's source cache.
[mode, root] = System.argv()
{:ok, _} = Application.ensure_all_started(:ex_dna)

paths =
  root
  |> Path.expand()
  |> Path.join("**/*.{ex,exs}")
  |> Path.wildcard()
  |> Enum.reject(&String.contains?(&1, "/fixtures/"))

if paths == [], do: raise("no Elixir files found in #{root}")

run =
  case mode do
    "disk" ->
      config = ExDNA.Config.new(paths: paths, reporters: [], on_error: :raise)

      fn ->
        {clones, count} = ExDNA.Detection.Detector.run(config)
        if count != length(paths), do: raise("analyzed #{count} of #{length(paths)} files")
        clones
      end

    "credo" ->
      {:ok, _} = Application.ensure_all_started(:credo)
      files = Enum.map(paths, &Credo.SourceFile.parse(File.read!(&1), &1))
      if Enum.any?(files, &(&1.status != :valid)), do: raise("invalid Credo input")
      if Enum.any?(files, &is_nil(Credo.SourceFile.ast(&1))), do: raise("missing Credo AST")
      fn -> Credo.Test.CheckRunner.run_check(files, ExDNA.Credo, paths: [], on_error: :raise) end
  end

:erlang.garbage_collect()
{us, results} = :timer.tc(run)

peak_mib =
  with {:ok, status} <- File.read("/proc/self/status"),
       [_, kb] <- Regex.run(~r/VmHWM:\s+(\d+)/, status) do
    String.to_integer(kb) / 1024
  else
    _ -> nil
  end

findings =
  case mode do
    "disk" ->
      Enum.map(results, fn clone ->
        locations =
          Enum.map(clone.fragments, &{Path.relative_to(&1.file, Path.expand(root)), &1.line})

        {clone.type, clone.mass, Enum.sort(locations)}
      end)

    "credo" ->
      Enum.map(results, &{&1.filename, &1.line_no, &1.message})
  end

signature =
  findings |> Enum.sort() |> :erlang.term_to_binary() |> then(&:crypto.hash(:sha256, &1))

IO.inspect(%{
  mode: mode,
  input_files: length(paths),
  seconds: us / 1_000_000,
  peak_mib: peak_mib,
  findings: length(results),
  signature: Base.encode16(signature)
})
