defmodule ExDNA.Detection.FragmentLoader do
  @moduledoc false

  alias ExDNA.Config
  alias ExDNA.Detection.{Clone, Pipeline}

  @type loader :: (String.t() -> {:ok, Macro.t(), String.t()} | :error)

  @spec snapshot(Macro.t(), String.t()) :: binary()
  def snapshot(ast, source) do
    :crypto.hash(:sha256, :erlang.term_to_binary({ast, source}))
  end

  @spec hydrate([Clone.t()], Config.t(), (String.t() ->
                                            {:ok, Macro.t(), String.t()} | :error | :skip)) ::
          {[Clone.t()], map()} | {:skipped, MapSet.t(String.t())}
  def hydrate(clones, config, loader) do
    requests =
      for clone <- clones, fragment <- clone.fragments do
        {fragment.file, {clone.type, fragment}}
      end

    {recovered, asts, skipped} =
      requests
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce({%{}, %{}, MapSet.new()}, fn {file, requested}, {recovered, asts, skipped} ->
        case loader.(file) do
          {:ok, ast, source} when not is_nil(ast) ->
            fragments = recover_file(file, ast, source, requested, config)
            {Map.merge(recovered, fragments), Map.put(asts, file, ast), skipped}

          :skip ->
            {recovered, asts, MapSet.put(skipped, file)}

          _ ->
            raise ArgumentError, "could not reload clone source: #{file}"
        end
      end)

    if MapSet.size(skipped) == 0 do
      {Enum.map(clones, &hydrate_clone(&1, recovered)), asts}
    else
      {:skipped, skipped}
    end
  end

  defp recover_file(file, ast, source, requested, config) do
    requested
    |> Enum.reject(fn {_type, fragment} -> Map.has_key?(fragment, :ast) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(%{}, fn {type, fragments}, recovered ->
      mode = Pipeline.fingerprint_config(config, type)

      available =
        ast
        |> Pipeline.fingerprint_ast(file, mode, source, include_sub_hashes: false)
        |> Map.new(&{&1.fragment_id, &1})

      Enum.reduce(fragments, recovered, fn fragment, acc ->
        candidate = fetch_fragment!(available, fragment)
        Map.put(acc, {file, type, fragment.fragment_id}, candidate)
      end)
    end)
  end

  defp fetch_fragment!(available, fragment) do
    case Map.fetch(available, fragment.fragment_id) do
      {:ok, candidate} ->
        verify_fragment!(fragment, candidate)
        candidate

      :error ->
        raise ArgumentError,
              "could not recover clone fragment: #{fragment.file}:#{fragment.line}"
    end
  end

  defp verify_fragment!(expected, actual) do
    keys = [:hash, :mass, :line, :line_range]

    if Map.take(expected, keys) != Map.take(actual, keys) do
      raise ArgumentError,
            "clone source changed during detection: #{expected.file}:#{expected.line}"
    end
  end

  defp hydrate_clone(%Clone{type: :type_iii} = clone, _recovered), do: clone

  defp hydrate_clone(clone, recovered) do
    if Enum.all?(clone.fragments, &Map.has_key?(&1, :ast)) do
      clone
    else
      fragments =
        Enum.map(clone.fragments, fn fragment ->
          Map.fetch!(recovered, {fragment.file, clone.type, fragment.fragment_id})
        end)

      Clone.from_fragments(fragments, clone.type)
    end
  end
end
