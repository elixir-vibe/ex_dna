defmodule ExDNA.Detection.CachedDetectorTest do
  use ExUnit.Case, async: true

  alias ExDNA.{Cache, Config}
  alias ExDNA.Detection.{CachedDetector, Detector, Pipeline}

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    cache_path = Path.join(dir, ".ex_dna_cache")
    write_duplicate_files(dir)

    config = Config.new(paths: [dir], reporters: [], min_mass: 5)
    {:ok, cache_path: cache_path, config: config, dir: dir}
  end

  test "an unchanged analysis returns cached clone groups", %{
    cache_path: cache_path,
    config: config
  } do
    assert {:ok, clones, 2} = CachedDetector.run(config, cache_path: cache_path)
    assert clones != []

    assert {:noop, ^clones, 2} = CachedDetector.run(config, cache_path: cache_path)
  end

  test "rejects legacy partial entries and clones outside the inventory", %{
    config: config,
    cache_path: path
  } do
    hash = Cache.config_hash(config)
    digests = config |> Pipeline.collect_files() |> Cache.source_digests()
    File.write!(path, :erlang.term_to_binary({5, hash, digests, []}))
    assert {:ok, [clone | _], 2} = CachedDetector.run(config, cache_path: path)
    [first | rest] = clone.fragments
    stale = %{clone | fragments: [%{first | file: "renamed.ex"} | rest]}
    Cache.write(%{digests: digests, clones: [stale]}, path, hash)
    assert {:ok, [^clone | _], 2} = CachedDetector.run(config, cache_path: path)
  end

  test "edits between lookup and fingerprinting cannot poison the cache", %{
    config: config,
    cache_path: path,
    dir: dir
  } do
    digests = config |> Pipeline.collect_files() |> Cache.source_digests()
    file = Path.join(dir, "dup_b.ex")
    original = File.read!(file)
    File.write!(file, "defmodule Changed, do: :ok")

    {result, warning} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        CachedDetector.run_cached(config, digests, &Detector.parse_file(&1, config),
          cache_path: path
        )
      end)

    assert result == {:ok, [], 1}
    assert warning =~ file
    File.write!(file, original)
    assert {:ok, [_ | _], 2} = CachedDetector.run(config, cache_path: path)
  end

  test "a skipped input cannot populate a complete cache", %{
    config: config,
    cache_path: path,
    dir: dir
  } do
    File.write!(Path.join(dir, "invalid.ex"), "defmodule Broken do")

    for _ <- 1..2 do
      assert {:ok, [_ | _], 2} = CachedDetector.run(config, cache_path: path)
    end

    refute File.exists?(path)
  end

  test "same-mtime content changes refresh analysis", %{
    cache_path: cache_path,
    config: config,
    dir: dir
  } do
    assert {:ok, clones, 2} = CachedDetector.run(config, cache_path: cache_path)
    assert clones != []

    file = Path.join(dir, "dup_b.ex")
    mtime = File.stat!(file, time: :posix).mtime
    File.write!(file, "defmodule Unique, do: nil")
    File.touch!(file, mtime)

    assert {:ok, [], 2} = CachedDetector.run(config, cache_path: cache_path)
  end

  test "removed files refresh analysis", %{cache_path: cache_path, config: config, dir: dir} do
    assert {:ok, clones, 2} = CachedDetector.run(config, cache_path: cache_path)
    assert clones != []

    File.rm!(Path.join(dir, "dup_b.ex"))

    assert {:ok, [], 1} = CachedDetector.run(config, cache_path: cache_path)
  end

  test "force refreshes an unchanged analysis", %{cache_path: cache_path, config: config} do
    assert {:ok, clones, 2} = CachedDetector.run(config, cache_path: cache_path)
    assert {:ok, refreshed, 2} = CachedDetector.run(config, cache_path: cache_path, force: true)

    assert clone_signatures(refreshed) == clone_signatures(clones)
  end

  test "cache stores clone results and source digests", %{
    cache_path: cache_path,
    config: config
  } do
    assert {:ok, _clones, 2} = CachedDetector.run(config, cache_path: cache_path)

    cached = Cache.read(cache_path, Cache.config_hash(config))
    assert cached.clones != []
    assert map_size(cached.digests) == 2
  end

  test "cache write failures do not fail analysis", %{config: config, dir: dir} do
    cache_path = Path.join(dir, "cache_directory")
    File.mkdir_p!(cache_path)

    assert {:ok, clones, 2} = CachedDetector.run(config, cache_path: cache_path)
    assert clones != []
  end

  defp write_duplicate_files(dir) do
    for name <- ~w(dup_a.ex dup_b.ex) do
      File.write!(Path.join(dir, name), """
      defmodule #{String.replace(name, ".ex", "") |> Macro.camelize()} do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)
    end
  end

  defp clone_signatures(clones) do
    clones
    |> Enum.map(&{&1.type, &1.mass})
    |> Enum.sort()
  end

  describe "run_on_pairs/3" do
    test "an unchanged analysis returns cached clone groups", %{
      cache_path: cache_path,
      config: config,
      dir: dir
    } do
      pairs = read_pairs(dir)

      assert {:ok, clones, 2} = CachedDetector.run_on_pairs(config, pairs, cache_path: cache_path)
      assert clones != []

      assert {:noop, ^clones, 2} =
               CachedDetector.run_on_pairs(config, pairs, cache_path: cache_path)
    end

    test "a changed source refreshes analysis", %{
      cache_path: cache_path,
      config: config,
      dir: dir
    } do
      assert {:ok, clones, 2} =
               CachedDetector.run_on_pairs(config, read_pairs(dir), cache_path: cache_path)

      assert clones != []

      File.write!(Path.join(dir, "dup_b.ex"), "defmodule Unique, do: nil")

      assert {:ok, [], 2} =
               CachedDetector.run_on_pairs(config, read_pairs(dir), cache_path: cache_path)
    end

    test "shares cache entries with filesystem runs over the same sources", %{
      cache_path: cache_path,
      config: config,
      dir: dir
    } do
      assert {:ok, clones, 2} = CachedDetector.run(config, cache_path: cache_path)

      assert {:noop, ^clones, 2} =
               CachedDetector.run_on_pairs(config, read_pairs(dir), cache_path: cache_path)
    end

    defp read_pairs(dir) do
      for name <- ~w(dup_a.ex dup_b.ex) do
        file = Path.join(dir, name)
        source = File.read!(file)
        {file, Code.string_to_quoted!(source, columns: true), source}
      end
    end
  end
end
