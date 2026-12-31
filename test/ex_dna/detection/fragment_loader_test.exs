defmodule ExDNA.Detection.FragmentLoaderTest do
  use ExUnit.Case, async: true

  alias ExDNA.Config
  alias ExDNA.Detection.{Clone, Detector, FragmentLoader, Pipeline}

  @body "def process(data), do: data |> Enum.map(fn x -> x * 2 end) |> Enum.filter(fn x -> x > 10 end) |> Enum.sort()"

  defp fixture(module, body \\ @body) do
    source = "defmodule #{module} do\n#{body}\nend"
    {Code.string_to_quoted!(source), source}
  end

  defp loader_for(files) do
    fn file ->
      case Map.fetch(files, file) do
        {:ok, {ast, source}} -> {:ok, ast, source}
        :error -> :error
      end
    end
  end

  test "exact file workers return metadata only; fuzzy mode keeps Type-I inputs" do
    files = %{"virtual.ex" => fixture("Example")}
    loader = loader_for(files)
    config = Config.new(min_mass: 3)

    assert {:ok, first, second, snapshot} =
             Detector.fingerprint_file(config, "virtual.ex", loader)

    assert byte_size(snapshot) == 32
    assert first != [] and second != []

    for f <- first ++ second do
      refute Map.has_key?(f, :ast)
      refute Map.has_key?(f, :sub_hashes)
      refute Map.has_key?(f, :source)
    end

    assert {:ok, fuzzy, compact, ^snapshot} =
             Detector.fingerprint_file(
               %{config | min_similarity: 0.7},
               "virtual.ex",
               loader
             )

    assert Enum.all?(fuzzy, &(Map.has_key?(&1, :ast) and Map.has_key?(&1, :sub_hashes)))
    assert Enum.all?(compact, &(not Map.has_key?(&1, :ast) and not Map.has_key?(&1, :sub_hashes)))
  end

  test "recovers same-line nested ASTs, grouped definitions and synthetic windows" do
    body = """
    @doc "ignored"
    def process(:a), do: outer(inner(:a))
    def process(:b), do: outer(inner(:b))
    def next(x), do: outer(inner(x))
    """

    {ast, source} = fixture("Example", body)
    config = Config.new(min_mass: 2)
    rich = Pipeline.fingerprint_ast(ast, "virtual.ex", config, source)
    assert Enum.any?(rich, &match?({:__block__, [], _}, &1.ast))
    assert Enum.any?(rich, &match?({:__ex_dna_grouped_def__, _, _}, &1.ast))
    assert Enum.count(rich, &(&1.line == 3)) > 1
    compact = Enum.map(rich, &Map.drop(&1, [:ast, :sub_hashes]))
    clones = Enum.map(compact, &Clone.from_fragments([&1], :type_ii))

    {hydrated, asts} =
      FragmentLoader.hydrate(clones, config, loader_for(%{"virtual.ex" => {ast, source}}))

    assert Enum.map(hydrated, &hd(&1.fragments).ast) == Enum.map(rich, & &1.ast)
    assert asts == %{"virtual.ex" => ast}

    assert Enum.all?(
             hydrated,
             &(Map.keys(hd(&1.fragments)) |> Enum.sort() == [:ast, :file, :line, :mass])
           )

    refute Enum.any?(
             hydrated,
             &Enum.any?(&1.source_snippets, fn s -> s =~ "__ex_dna_grouped_def__" end)
           )
  end

  test "loader and legacy paths agree for exact, renamed, fuzzy and suppressed code" do
    files = %{
      "virtual_a.ex" => fixture("Nested.A"),
      "virtual_b.ex" => fixture("Nested.B"),
      "renamed.ex" => fixture("Nested.C", String.replace(@body, "data", "values")),
      "fuzzy.ex" => fixture("Nested.D", String.replace(@body, "Enum.sort()", "Enum.take(5)")),
      "suppressed.ex" => fixture("Suppressed", "# ex_dna:disable-for-next-line\n" <> @body)
    }

    pairs = Enum.map(files, fn {file, {ast, source}} -> {file, ast, source} end)

    for similarity <- [1.0, 0.7] do
      config = Config.new(min_mass: 5, min_similarity: similarity)
      {expected, 5} = Detector.run(config, pairs)
      {actual, 5} = Detector.run_from_files(config, Map.keys(files), loader_for(files))
      assert canonical(actual) == canonical(expected)
      assert Enum.any?(actual, &(&1.type == :type_i))
      assert Enum.any?(actual, &(&1.type == :type_ii))
      if similarity < 1.0, do: assert(Enum.any?(actual, &(&1.type == :type_iii)))
      refute Enum.any?(actual, fn c -> Enum.any?(c.fragments, &(&1.file == "suppressed.ex")) end)
      assert Enum.any?(actual, &match?(%{modules: [_, _ | _]}, &1.behaviour_suggestion))
    end
  end

  test "loads in workers and reloads only surviving files once" do
    owner = self()
    counts = :ets.new(:loads, [:set, :public])

    files = %{
      "a.ex" => fixture("A"),
      "b.ex" => fixture("B"),
      "unique.ex" => fixture("Unique", "def other, do: :ok")
    }

    base_loader = loader_for(files)

    loader = fn file ->
      count = :ets.update_counter(counts, file, {2, 1}, {file, 0})
      send(owner, {:loaded, file, self(), count})
      base_loader.(file)
    end

    config = Config.new(min_mass: 10)
    assert {[_ | _], 3} = Detector.run_from_files(config, Map.keys(files), loader)

    for file <- ["a.ex", "b.ex"] do
      assert :ets.lookup(counts, file) == [{file, 2}]
      assert_receive {:loaded, ^file, pid, 1}
      assert pid != owner
      assert_receive {:loaded, ^file, _, 2}
    end

    assert :ets.lookup(counts, "unique.ex") == [{"unique.ex", 1}]
    :ets.delete_all_objects(counts)

    assert {[], 3} =
             Detector.run_from_files(%{config | min_occurrences: 3}, Map.keys(files), loader)

    assert Enum.all?(:ets.tab2list(counts), fn {_, n} -> n == 1 end)
  end

  test "initial load failures skip files but recovery failures are explicit" do
    config = Config.new(min_mass: 5)
    assert {[], 0} = Detector.run_from_files(config, ["missing.ex"], fn _ -> :error end)
    {ast, source} = fixture("A")

    [fragment | _] =
      Pipeline.fingerprint_ast(ast, "a.ex", config, source,
        include_ast: false,
        include_sub_hashes: false
      )

    clone = Clone.from_fragments([fragment], :type_ii)

    assert_raise ArgumentError, ~r/a.ex/, fn ->
      FragmentLoader.hydrate([clone], config, fn _ -> :error end)
    end

    changed = fixture("Changed", "def unrelated(x), do: x")

    assert_raise ArgumentError, ~r/a.ex/, fn ->
      FragmentLoader.hydrate([clone], config, loader_for(%{"a.ex" => changed}))
    end
  end

  test "failed reloads exclude only the failed file and reapply occurrence limits" do
    files = %{"a.ex" => fixture("A"), "b.ex" => fixture("B"), "c.ex" => fixture("C")}
    base = loader_for(files)
    owner = self()

    loader = fn file ->
      if file == "b.ex" and self() == owner, do: :error, else: base.(file)
    end

    config = Config.new(min_mass: 10)
    run = fn opts -> Detector.run_from_files(opts, Map.keys(files), loader) end
    {{clones, 2}, warning} = ExUnit.CaptureIO.with_io(:stderr, fn -> run.(config) end)
    assert warning =~ "b.ex"
    assert {expected, 2} = Detector.run_from_files(config, ["a.ex", "c.ex"], base)
    assert expected != [] and canonical(clones) == canonical(expected)

    assert {{[], 2}, _} =
             ExUnit.CaptureIO.with_io(:stderr, fn -> run.(%{config | min_occurrences: 3}) end)

    assert_raise ExDNA.Detection.AnalysisError, ~r/b\.ex/, fn ->
      run.(%{config | on_error: :raise})
    end
  end

  test "empty and nil legacy inputs retain analyzed counts" do
    config = Config.new([])
    assert {[], 0} = Detector.run_from_files(config, [], fn _ -> flunk("unexpected load") end)
    assert {[], 0} = Detector.run(config, [{"nil.ex", nil, ""}])
  end

  test "cached ASTs and source override modified disk files for snippets and module names" do
    path = Path.join(System.tmp_dir!(), "exdna_cached_#{System.unique_integer([:positive])}.ex")
    File.write!(path, "# ex_dna:disable-for-this-file\ndefmodule Wrong, do: nil")
    on_exit(fn -> File.rm(path) end)
    files = %{path => fixture("Cache.A"), "absent_b.ex" => fixture("Cache.B")}

    {clones, 2} =
      Detector.run_from_files(Config.new(min_mass: 10), Map.keys(files), loader_for(files))

    assert Enum.any?(clones, fn c ->
             c.behaviour_suggestion &&
               Enum.sort(c.behaviour_suggestion.modules) == ["Cache.A", "Cache.B"]
           end)

    assert Enum.any?(clones, fn c ->
             Enum.any?(c.source_snippets, &String.contains?(&1, "def process"))
           end)
  end

  test "file loading is bounded by the scheduler count" do
    owner = self()
    limit = System.schedulers_online()
    files = Enum.map(1..(limit + 2), &"file_#{&1}.ex")
    {ast, source} = fixture("Unique", "def unique, do: :ok")

    loader = fn file ->
      send(owner, {:waiting, file, self()})

      receive do
        :continue -> {:ok, ast, source}
      end
    end

    runner =
      Task.async(fn -> Detector.run_from_files(Config.new(min_mass: 100_000), files, loader) end)

    pids =
      for _ <- 1..limit do
        assert_receive {:waiting, _file, pid}, 1_000
        pid
      end

    assert length(Enum.uniq(pids)) == limit
    refute_receive {:waiting, _, _}, 20
    Enum.each(pids, &send(&1, :continue))

    for _ <- 1..2 do
      assert_receive {:waiting, _file, pid}, 1_000
      send(pid, :continue)
    end

    assert Task.await(runner) == {[], limit + 2}
  end

  test "loader exceptions are not converted into skipped files" do
    assert_raise RuntimeError, "load failed", fn ->
      Detector.fingerprint_file(Config.new([]), "bad.ex", fn _ -> raise "load failed" end)
    end
  end

  test "changed reloads reject stale exact and fuzzy reports, including source-only changes" do
    files = %{"a.ex" => fixture("A"), "b.ex" => fixture("B")}

    mutations = [
      fn {_ast, source} ->
        changed = String.replace(source, @body, "def unrelated, do: :ok")
        {Code.string_to_quoted!(changed), changed}
      end,
      fn {_ast, source} ->
        changed = String.replace(source, "defmodule ", "defmodule Changed")
        {Code.string_to_quoted!(changed), changed}
      end,
      fn {ast, source} -> {ast, "# ex_dna:disable-for-this-file\n" <> source} end
    ]

    for similarity <- [0.7, 1.0], mutate <- mutations do
      counts = :ets.new(:changed_loads, [:set, :public])

      loader = fn file ->
        count = :ets.update_counter(counts, file, {2, 1}, {file, 0})
        {ast, source} = if count == 1, do: files[file], else: mutate.(files[file])
        {:ok, ast, source}
      end

      assert_raise ArgumentError, ~r/[ab]\.ex/, fn ->
        Detector.run_from_files(
          Config.new(min_mass: 10, min_similarity: similarity),
          Map.keys(files),
          loader
        )
      end

      :ets.delete(counts)
    end
  end

  defp canonical_behaviour(nil), do: nil
  defp canonical_behaviour(s), do: %{s | modules: Enum.sort(s.modules)}
  defp canonical_suggestion(nil), do: nil
  defp canonical_suggestion(s), do: %{s | call_sites: Enum.sort(s.call_sites)}

  defp canonical(clones) do
    clones
    |> Enum.map(fn c ->
      %{
        c
        | fragments: Enum.sort(c.fragments),
          source_snippets: Enum.sort(c.source_snippets),
          behaviour_suggestion: canonical_behaviour(c.behaviour_suggestion),
          suggestion: canonical_suggestion(c.suggestion)
      }
    end)
    |> Enum.sort()
  end
end
