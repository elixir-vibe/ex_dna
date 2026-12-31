defmodule ExDNA.Detection.Detector do
  @moduledoc """
  Orchestrates the clone detection pipeline.

  1. Collect files matching the configured paths/globs.
  2. Parse each file into an AST.
  3. Extract fingerprinted fragments from every AST.
  4. Group fragments by hash — groups of 2+ are clones.
  5. Filter out nested/overlapping clones.
  """

  alias ExDNA.Config
  alias ExDNA.Detection.{AnalysisError, Clone, Filter, FragmentLoader, Fuzzy, Pipeline}
  alias ExDNA.Refactor.BehaviourSuggestion

  @doc """
  Run detection for the given config. Returns a list of `Clone` structs.
  """
  @spec run(Config.t()) :: {[Clone.t()], non_neg_integer()}
  def run(%Config{} = config) do
    run_from_files(config, Pipeline.collect_files(config), &parse_file(&1, config))
  end

  @doc """
  Run detection on pre-parsed ASTs.

  Accepts a list of `{filename, ast}` or `{filename, ast, source}` tuples
  (e.g. from Credo's ETS cache) and skips parsing entirely.
  """
  @spec run(Config.t(), [{String.t(), Macro.t()} | {String.t(), Macro.t(), String.t()}]) ::
          {[Clone.t()], non_neg_integer()}
  def run(%Config{} = config, file_ast_pairs) when is_list(file_ast_pairs) do
    {clones, _complete} = run_detection(config, file_ast_pairs)
    {clones, count_parsed(file_ast_pairs)}
  end

  @doc false
  @spec count_parsed([{String.t(), Macro.t()} | {String.t(), Macro.t(), String.t()}]) ::
          non_neg_integer()
  def count_parsed(file_ast_pairs) do
    Enum.count(file_ast_pairs, fn
      {_, ast} -> ast != nil
      {_, ast, _} -> ast != nil
    end)
  end

  @doc """
  Run detection with bounded file loading. The loader is invoked inside each
  fingerprint worker, then again only for files that appear in reported clones.
  """
  @spec run_from_files(Config.t(), [String.t()], FragmentLoader.loader()) ::
          {[Clone.t()], non_neg_integer()}
  def run_from_files(%Config{} = config, filenames, loader) do
    {type_i, type_ii, count, snapshots} =
      filenames
      |> Task.async_stream(
        fn file ->
          {file, guarded(fn -> fingerprint_file(config, file, loader) end)}
        end,
        max_concurrency: System.schedulers_online(),
        timeout: :infinity,
        ordered: false
      )
      |> Enum.reduce({[], [], 0, %{}}, fn
        {:ok, {file, {:ok, first, second, snapshot}}},
        {all_first, all_second, count, snapshots} ->
          {[first | all_first], [second | all_second], count + 1,
           Map.put(snapshots, file, snapshot)}

        {:ok, {_file, :error}}, acc ->
          acc

        {:ok, {file, {:error, reason}}}, acc ->
          handle_failure(config, file, reason)
          acc

        {:exit, reason}, _acc ->
          exit(reason)
      end)

    checked_loader = &load_snapshot(&1, loader, snapshots, config)
    detect_loaded(config, List.flatten(type_i), List.flatten(type_ii), checked_loader, count)
  end

  defp detect_loaded(config, first, second, loader, count) do
    case detect_from_fragments(config, first, second, loader) do
      {:skipped, files} ->
        # Removing a match can expose clones previously pruned as nested.
        failed? = &MapSet.member?(files, &1.file)

        detect_loaded(
          config,
          Enum.reject(first, failed?),
          Enum.reject(second, failed?),
          loader,
          count - MapSet.size(files)
        )

      clones ->
        {clones, count}
    end
  end

  defp load_snapshot(file, loader, snapshots, config) do
    case guarded(fn -> loader.(file) end) do
      {:ok, ast, source} = loaded when not is_nil(ast) ->
        if FragmentLoader.snapshot(ast, source) != Map.fetch!(snapshots, file) do
          raise ArgumentError, "clone source changed during detection: #{file}"
        end

        loaded

      {:error, reason} ->
        handle_failure(config, file, reason)
        :skip

      _ ->
        handle_failure(config, file, :reload_failed)
        :skip
    end
  end

  @doc false
  @spec fingerprint_file(Config.t(), String.t(), FragmentLoader.loader()) ::
          {:ok, [map()], [map()], binary()} | :error
  def fingerprint_file(config, file, loader) do
    case loader.(file) do
      {:ok, ast, source} when not is_nil(ast) ->
        fuzzy? = config.min_similarity < 1.0

        {first, second} =
          case Pipeline.prepare_ast(ast, source) do
            :suppressed ->
              {[], []}

            {:ok, prepared} ->
              {Pipeline.fingerprint_prepared(
                 prepared,
                 file,
                 Pipeline.fingerprint_config(config, :type_i),
                 include_ast: fuzzy?,
                 include_sub_hashes: fuzzy?
               ),
               Pipeline.fingerprint_prepared(
                 prepared,
                 file,
                 Pipeline.fingerprint_config(config, :type_ii),
                 include_ast: false,
                 include_sub_hashes: false
               )}
          end

        {:ok, first, second, FragmentLoader.snapshot(ast, source)}

      :error ->
        :error

      {:ok, nil, _source} ->
        :error
    end
  end

  @doc false
  @spec run_from_fragments(Config.t(), [map()], [map()], [
          {String.t(), Macro.t()} | {String.t(), Macro.t(), String.t()}
        ]) :: [Clone.t()]
  def run_from_fragments(%Config{} = config, type_i_fragments, type_ii_fragments, file_ast_pairs)
      when is_list(type_i_fragments) and is_list(type_ii_fragments) and is_list(file_ast_pairs) do
    detect_from_fragments(config, type_i_fragments, type_ii_fragments, file_ast_pairs)
  end

  @doc false
  def run_detection(config, file_ast_pairs) do
    type_i_config = Pipeline.fingerprint_config(config, :type_i)
    type_ii_config = Pipeline.fingerprint_config(config, :type_ii)

    {type_i_fragments, type_ii_fragments, complete} =
      Enum.reduce(file_ast_pairs, {[], [], true}, fn pair, {first, second, complete} ->
        case fingerprint_pair(pair, type_i_config, type_ii_config) do
          {:ok, a, b} ->
            {a ++ first, b ++ second, complete}

          {:error, reason} ->
            handle_failure(config, elem(pair, 0), reason)
            {first, second, false}
        end
      end)

    {detect_from_fragments(config, type_i_fragments, type_ii_fragments, file_ast_pairs), complete}
  end

  defp detect_from_fragments(config, type_i_fragments, type_ii_fragments, file_ast_pairs) do
    type_i_clones = Pipeline.find_clones(type_i_fragments, :type_i)

    type_ii_clones =
      type_ii_fragments
      |> Pipeline.find_clones(:type_ii)
      |> reject_already_found(type_i_clones)

    exact_clones =
      (type_i_clones ++ type_ii_clones)
      |> Filter.prune_nested()

    type_iii_clones = find_fuzzy_clones(type_i_fragments, exact_clones, config)

    survivors =
      (exact_clones ++ type_iii_clones)
      |> Enum.filter(&(length(&1.fragments) >= config.min_occurrences))

    case prepare_reports(survivors, config, file_ast_pairs) do
      {:skipped, _} = skipped ->
        skipped

      {hydrated, asts} ->
        hydrated
        |> Enum.map(&Pipeline.attach_suggestion/1)
        |> BehaviourSuggestion.analyze(asts)
        |> Enum.sort_by(& &1.mass, :desc)
    end
  end

  defp prepare_reports(clones, config, loader) when is_function(loader, 1) do
    FragmentLoader.hydrate(clones, config, loader)
  end

  defp prepare_reports(clones, _config, pairs) do
    needed = MapSet.new(for clone <- clones, fragment <- clone.fragments, do: fragment.file)
    asts = pairs |> Enum.filter(&MapSet.member?(needed, elem(&1, 0))) |> ast_map()
    {clones, asts}
  end

  @doc false
  def parse_file(file, config) do
    with {:ok, source} <- File.read(file),
         {:ok, ast} <- Pipeline.parse_with_timeout(source, file, config.parse_timeout) do
      {:ok, ast, source}
    else
      _ -> :error
    end
  end

  defp fingerprint_pair(pair, first, second) do
    guarded(fn ->
      file = elem(pair, 0)
      ast = elem(pair, 1)

      source = pair_source(pair)

      case Pipeline.prepare_ast(ast, source) do
        :suppressed ->
          {:ok, [], []}

        {:ok, prepared} ->
          {:ok, Pipeline.fingerprint_prepared(prepared, file, first),
           Pipeline.fingerprint_prepared(prepared, file, second)}
      end
    end)
  end

  defp pair_source({_, _, text}), do: text
  defp pair_source({file, _}), do: if(File.regular?(file), do: File.read!(file), else: "")

  defp guarded(fun) do
    fun.()
  rescue
    exception -> {:error, {exception, __STACKTRACE__}}
  catch
    :throw, value -> {:error, {{:nocatch, value}, __STACKTRACE__}}
    :exit, reason -> {:error, reason}
  end

  defp handle_failure(%Config{on_error: :raise}, file, reason) do
    raise AnalysisError, file: file, reason: reason
  end

  defp handle_failure(%Config{on_error: :warn}, file, reason) do
    IO.puts(:stderr, "warning: ExDNA skipped #{file}: " <> Exception.format_exit(reason))
  end

  defp ast_map(file_ast_pairs) do
    Map.new(file_ast_pairs, fn
      {file, ast} -> {file, ast}
      {file, ast, _source} -> {file, ast}
    end)
  end

  defp find_fuzzy_clones(_fragments, _exact_clones, %Config{min_similarity: s}) when s >= 1.0,
    do: []

  defp find_fuzzy_clones(fragments, exact_clones, config) do
    exact_locations =
      exact_clones
      |> Enum.flat_map(fn c -> Enum.map(c.fragments, &{&1.file, &1.line}) end)
      |> MapSet.new()

    exact_hashes = MapSet.new(exact_clones, & &1.hash)

    min_fuzzy_mass = config.min_fuzzy_mass || config.min_mass * 2

    normalizer_opts = [
      literal_mode: config.literal_mode,
      normalize_pipes: config.normalize_pipes,
      normalize_variables: true
    ]

    fragments
    |> Enum.filter(fn f -> f.mass >= min_fuzzy_mass end)
    |> Fuzzy.detect(config.min_similarity, exact_hashes,
      mass_tolerance: config.mass_tolerance,
      normalizer_opts: normalizer_opts
    )
    |> Enum.reject(fn clone ->
      Enum.any?(clone.fragments, fn f -> MapSet.member?(exact_locations, {f.file, f.line}) end)
    end)
  end

  defp reject_already_found(type_ii, type_i) do
    type_i_locations = MapSet.new(type_i, &clone_location_signature/1)

    Enum.reject(type_ii, fn clone ->
      MapSet.member?(type_i_locations, clone_location_signature(clone))
    end)
  end

  defp clone_location_signature(clone) do
    clone.fragments
    |> Enum.map(&{&1.file, &1.line, &1.mass})
    |> Enum.sort()
  end
end
