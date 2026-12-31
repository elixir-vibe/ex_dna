defmodule ExDNA.Detection.CachedDetector do
  @moduledoc """
  Adds complete-result caching to clone detection.

  Unchanged runs return the previously detected clone groups without rerunning
  detection. When any source changes, normal full detection refreshes the result;
  this avoids a large fragment cache whose serialization cost exceeded the work
  it saved.
  """

  alias ExDNA.{Cache, Config}
  alias ExDNA.Detection.{Detector, Pipeline}

  @type status :: :ok | :noop
  @type result :: {status(), [ExDNA.Detection.Clone.t()], non_neg_integer()}

  @doc """
  Run cached detection for `config`.

  Pass `:force` to refresh detection even when every source digest is current,
  and `:cache_path` to override the configured cache location.
  """
  @spec run(Config.t(), keyword()) :: result()
  def run(%Config{} = config, opts \\ []) do
    digests = config |> Pipeline.collect_files() |> Cache.source_digests()
    run_cached(config, digests, &Detector.parse_file(&1, config), opts)
  end

  @doc false
  def run_cached(config, digests, loader, opts \\ []) do
    run_cached(config, opts, digests, map_size(digests), fn ->
      files = digests |> Map.keys() |> Enum.sort()

      {clones, count} =
        Detector.run_from_files(config, files, &load_verified(&1, loader, digests))

      {clones, count, count == length(files)}
    end)
  end

  @doc """
  Run cached detection on pre-parsed ASTs, as accepted by `Detector.run/2`.

  Digests come from the supplied source text (or the file on disk for
  `{file, ast}` pairs) keyed by the file's expanded path, so a filesystem run
  and an in-memory run over the same sources validate the same cache entry.
  """
  @spec run_on_pairs(
          Config.t(),
          [{String.t(), Macro.t()} | {String.t(), Macro.t(), String.t()}],
          keyword()
        ) :: result()
  def run_on_pairs(%Config{} = config, file_ast_pairs, opts \\ [])
      when is_list(file_ast_pairs) do
    count = Detector.count_parsed(file_ast_pairs)
    digests = pair_digests(file_ast_pairs)

    run_cached(config, opts, digests, count, fn ->
      {clones, complete} = Detector.run_detection(config, file_ast_pairs)
      {clones, count, complete and count == length(file_ast_pairs)}
    end)
  end

  defp run_cached(config, opts, current_digests, files_count, detect) do
    cache_path = Keyword.get(opts, :cache_path, config.cache_path)
    force? = Keyword.get(opts, :force, false)
    config_hash = Cache.config_hash(config)
    cached = Cache.read(cache_path, config_hash)

    if not force? and reusable?(cached, current_digests) do
      {:noop, cached.clones, files_count}
    else
      {clones, files_analyzed, complete} = detect.()

      if complete and files_analyzed == map_size(current_digests) do
        Cache.write(%{digests: current_digests, clones: clones}, cache_path, config_hash)
      end

      {:ok, clones, files_analyzed}
    end
  end

  defp reusable?(%{digests: digests, clones: clones}, digests) when is_list(clones) do
    Enum.all?(clones, fn clone ->
      Enum.all?(clone.fragments, &Map.has_key?(digests, Path.expand(&1.file)))
    end)
  end

  defp reusable?(_, _), do: false

  defp load_verified(file, loader, digests) do
    with {:ok, _, source} = loaded <- loader.(file) do
      if Cache.source_digest(source) != Map.fetch!(digests, file) do
        raise ArgumentError, "source changed since cache lookup: #{file}"
      end

      loaded
    end
  end

  defp pair_digests(file_ast_pairs) do
    Map.new(file_ast_pairs, fn
      {file, _ast, source} -> {Path.expand(file), Cache.source_digest(source)}
      {file, _ast} -> {Path.expand(file), Cache.file_digest(file)}
    end)
  end
end
