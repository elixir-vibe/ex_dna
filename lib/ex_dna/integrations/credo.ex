if Code.ensure_loaded?(Credo.Check) do
  defmodule ExDNA.Credo do
    @moduledoc """
    Credo check that detects code duplication using ExDNA's detection engine.

    Replaces `Credo.Check.Design.DuplicatedCode` with AST-aware detection:
    variable normalization (Type-II), near-miss matching (Type-III),
    pipe normalization, and refactoring suggestions.

    ## Setup

    Use as a Credo plugin (recommended) — automatically registers the check
    and disables the built-in `DuplicatedCode`:

        # .credo.exs
        %{
          configs: [
            %{
              name: "default",
              plugins: [{ExDNA.Credo, []}]
            }
          ]
        }

    Or add directly to the `:enabled` checks list:

        {ExDNA.Credo, []}

    And disable the built-in check:

        {Credo.Check.Design.DuplicatedCode, false}

    ## Parameters

    All ExDNA options are exposed as check params:

        {ExDNA.Credo, [
          min_mass: 40,
          min_occurrences: 3,
          literal_mode: :abstract,
          excluded_macros: [:schema, :pipe_through],
          normalize_pipes: true,
          min_similarity: 0.85,
          cache: true
        ]}

    With `cache: true` an unchanged source tree reuses the previous clone
    result instead of re-fingerprinting every file on each `mix credo` run.
    The cache file defaults to `.ex_dna_cache` and is shared with `mix ex_dna
    --cache` and the incremental compiler.
    """

    use Credo.Check,
      id: "EX9001",
      run_on_all: true,
      base_priority: :higher,
      category: :design,
      tags: [:ex_dna],
      param_defaults: [
        min_mass: 30,
        min_occurrences: 2,
        literal_mode: :keep,
        excluded_macros: [],
        normalize_pipes: false,
        min_similarity: 1.0,
        paths: ExDNA.Config.default(:paths),
        ignore: ExDNA.Config.default(:ignore),
        on_error: ExDNA.Config.default(:on_error),
        cache: ExDNA.Config.default(:cache),
        cache_path: ExDNA.Config.default(:cache_path)
      ],
      explanations: [
        check: """
        Code should not be copy-pasted in a codebase when there is room to
        abstract the copied functionality in a meaningful way.

        ExDNA detects three types of clones:

        - **Type I** — exact copies (modulo whitespace/comments)
        - **Type II** — same structure with renamed variables or different literals
        - **Type III** — near-miss clones (similar structure with minor edits)

        Each clone comes with a refactoring suggestion: extract function,
        extract macro, or extract behaviour.

        Run `mix ex_dna.explain N` for a detailed breakdown of any clone.
        """,
        params: [
          min_mass: "Minimum AST node count for a code fragment to be considered.",
          min_occurrences: "Minimum number of code occurrences to label a clone",
          literal_mode:
            "`keep` for exact clones only (Type-I), `abstract` to also detect renamed-variable clones (Type-II).",
          excluded_macros:
            "List of macro names whose bodies are skipped entirely (e.g. `[:schema, :pipe_through]`).",
          normalize_pipes: "When `true`, `x |> f()` and `f(x)` are treated as identical.",
          min_similarity:
            "Similarity threshold for near-miss clones (0.0–1.0). Values below 1.0 enable Type-III detection.",
          paths: "Files or directories to analyze. Defaults to ExDNA's CLI default: lib/.",
          ignore: "Glob patterns to exclude from analysis.",
          on_error:
            "`:warn` skips a file whose analysis crashes and prints a warning; `:raise` fails the check instead.",
          cache: "When `true`, reuse the previous clone result while no analyzed source changed.",
          cache_path: "Location of the result cache file."
        ]
      ]

    @default_config """
    %{
      configs: [
        %{
          name: "default",
          checks: %{
            extra: [
              {ExDNA.Credo, []}
            ],
            disabled: [
              {Credo.Check.Design.DuplicatedCode, false}
            ]
          }
        }
      ]
    }
    """

    import Credo.Plugin

    @doc """
    Initializes ExDNA as a Credo plugin.

    Registers the duplication check and disables the built-in `DuplicatedCode`.
    Plugin params are forwarded as check params:

        plugins: [{ExDNA.Credo, [min_mass: 40, literal_mode: :abstract]}]
    """
    def init(exec) do
      register_default_config(exec, default_config(exec))
    end

    alias Credo.Execution.ExecutionIssues
    alias ExDNA.Config
    alias ExDNA.Detection.{CachedDetector, Detector, Pipeline}

    @doc false
    @impl true
    def run_on_all_source_files(exec, source_files, params) do
      config = build_config(params)

      files =
        source_files
        |> filter_source_files(config)
        |> Enum.filter(&(&1.status == :valid))

      source_file_index = Map.new(files, &{Path.expand(&1.filename), &1})
      filenames = Enum.map(files, & &1.filename)

      loader = fn file ->
        source_file = Map.fetch!(source_file_index, Path.expand(file))
        {:ok, Credo.SourceFile.ast(source_file), Credo.SourceFile.source(source_file)}
      end

      detect_clones(config, filenames, source_file_index, loader)
      |> Enum.each(&append_issues(&1, exec, source_file_index, params))

      :ok
    end

    defp detect_clones(%Config{cache: true} = config, _filenames, index, loader) do
      digests = Map.new(index, fn {path, sf} -> {path, Base.decode16!(sf.hash, case: :mixed)} end)
      {_status, clones, _count} = CachedDetector.run_cached(config, digests, loader)
      clones
    end

    defp detect_clones(config, filenames, _index, loader) do
      {clones, _count} = Detector.run_from_files(config, filenames, loader)
      clones
    end

    defp append_issues(clone, exec, source_file_index, params) do
      for frag <- clone.fragments,
          source_file = source_file_index[Path.expand(frag.file)],
          source_file != nil,
          others = other_locations(clone.fragments, frag),
          others != [] do
        issue_meta = IssueMeta.for(source_file, params)

        issue =
          format_issue(issue_meta,
            message: build_message(clone, format_locations(others, source_file_index)),
            line_no: frag.line,
            trigger: Issue.no_trigger(),
            severity: Severity.compute(length(clone.fragments), 1)
          )

        ExecutionIssues.append(exec, source_file, issue)
      end
    end

    defp other_locations(fragments, current) do
      fragments
      |> Enum.reject(&same_location?(&1, current))
      |> Enum.uniq_by(&{&1.file, &1.line})
    end

    defp same_location?(left, right) do
      left.file == right.file and left.line == right.line
    end

    defp format_locations(fragments, index) do
      Enum.map_join(fragments, ", ", fn f ->
        "#{index[Path.expand(f.file)].filename}:#{f.line}"
      end)
    end

    defp build_config(params) do
      Config.new(
        reporters: [],
        min_mass: Params.get(params, :min_mass, __MODULE__),
        min_occurrences: Params.get(params, :min_occurrences, __MODULE__),
        literal_mode: Params.get(params, :literal_mode, __MODULE__),
        excluded_macros: Params.get(params, :excluded_macros, __MODULE__),
        normalize_pipes: Params.get(params, :normalize_pipes, __MODULE__),
        min_similarity: Params.get(params, :min_similarity, __MODULE__),
        paths: Params.get(params, :paths, __MODULE__),
        ignore: Params.get(params, :ignore, __MODULE__),
        on_error: Params.get(params, :on_error, __MODULE__),
        cache: Params.get(params, :cache, __MODULE__),
        cache_path: Params.get(params, :cache_path, __MODULE__)
      )
    end

    defp default_config(exec) do
      params = Keyword.get(exec.plugins, __MODULE__, [])
      String.replace(@default_config, "{ExDNA.Credo, []}", "{ExDNA.Credo, #{inspect(params)}}")
    end

    defp filter_source_files(source_files, %Config{paths: []}), do: source_files

    defp filter_source_files(source_files, config) do
      included_files =
        config
        |> Pipeline.collect_files()
        |> Enum.map(&Path.expand/1)
        |> MapSet.new()

      Enum.filter(source_files, fn source_file ->
        MapSet.member?(included_files, Path.expand(source_file.filename))
      end)
    end

    defp build_message(clone, others) do
      type_label =
        case clone.type do
          :type_i -> "exact"
          :type_ii -> "renamed"
          :type_iii -> "near-miss"
        end

      suggestion =
        case clone.suggestion do
          %{kind: :extract_function, name: name, params: p} ->
            args = Enum.join(p, ", ")
            " → extract #{name}(#{args})"

          _ ->
            ""
        end

      "Duplicate code (#{type_label}, mass: #{clone.mass}) also in #{others}.#{suggestion}"
    end
  end
end
