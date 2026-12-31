defmodule ExDNA.Detection.Pipeline do
  @moduledoc false

  alias ExDNA.AST.{Annotator, ClauseGrouper, Fingerprint}
  alias ExDNA.Config
  alias ExDNA.Detection.Clone
  alias ExDNA.Refactor.Suggestion

  @spec fingerprint_config(Config.t(), :type_i | :type_ii) :: map()
  def fingerprint_config(config, :type_i) do
    config |> Map.from_struct() |> Map.merge(%{literal_mode: :keep, normalize_variables: false})
  end

  def fingerprint_config(config, :type_ii) do
    config |> Map.from_struct() |> Map.put(:normalize_variables, true)
  end

  @spec collect_files(Config.t()) :: [String.t()]
  def collect_files(%Config{paths: paths, ignore: ignore_patterns}) do
    ignored_files =
      ignore_patterns
      |> Enum.flat_map(&Path.wildcard/1)
      |> Enum.map(&Path.expand/1)
      |> MapSet.new()

    paths
    |> Enum.flat_map(&expand_path/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.reject(&MapSet.member?(ignored_files, &1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec parse_and_fingerprint(String.t(), Config.t()) :: [Fingerprint.fragment()]
  def parse_and_fingerprint(file, config) do
    with {:ok, source} <- File.read(file),
         {:ok, ast} <- parse_with_timeout(source, file, config.parse_timeout) do
      fingerprint_ast(ast, file, config, source)
    else
      _ -> []
    end
  end

  @doc """
  Fingerprint a pre-parsed AST for the given file path.

  Use this when the AST is already available (e.g. from Credo's ETS cache)
  to avoid re-parsing.
  """
  @spec fingerprint_ast(Macro.t(), String.t(), Config.t()) :: [Fingerprint.fragment()]
  def fingerprint_ast(ast, file, config) do
    source = if File.regular?(file), do: File.read!(file), else: ""
    fingerprint_ast(ast, file, config, source)
  end

  @spec fingerprint_ast(Macro.t(), String.t(), Config.t() | map(), String.t(), keyword()) :: [
          Fingerprint.fragment()
        ]
  def fingerprint_ast(ast, file, config, source, opts \\ []) do
    case prepare_ast(ast, source) do
      :suppressed -> []
      {:ok, prepared} -> fingerprint_prepared(prepared, file, config, opts)
    end
  end

  @doc """
  Apply source-level suppression and clause grouping once, so the result can
  be fingerprinted under several configurations without repeating that work.
  """
  @spec prepare_ast(Macro.t(), String.t()) :: {:ok, Macro.t()} | :suppressed
  def prepare_ast(ast, source) do
    case Annotator.suppressed_lines(source) do
      :all ->
        :suppressed

      ignored_lines ->
        prepared =
          ast
          |> Annotator.strip_suppressed(ignored_lines)
          |> ClauseGrouper.group()

        {:ok, prepared}
    end
  end

  @doc """
  Fingerprint an AST returned by `prepare_ast/2`.
  """
  @spec fingerprint_prepared(Macro.t(), String.t(), Config.t() | map(), keyword()) ::
          [Fingerprint.fragment()]
  def fingerprint_prepared(ast, file, config, opts \\ []) do
    Fingerprint.fragments(ast, file, config.min_mass,
      include_ast: Keyword.get(opts, :include_ast, true),
      include_sub_hashes: Keyword.get(opts, :include_sub_hashes, true),
      literal_mode: config.literal_mode,
      normalize_pipes: config.normalize_pipes,
      excluded_macros: config.excluded_macros,
      ignored_attributes: config.ignored_attributes,
      max_window_size: config.max_window_size,
      max_module_forms: config.max_module_forms,
      normalize_variables: Map.get(config, :normalize_variables, true)
    )
  end

  @spec find_clones([Fingerprint.fragment()], Clone.clone_type()) :: [Clone.t()]
  def find_clones(fragments, type) do
    fragments
    |> Enum.group_by(& &1.hash)
    |> Enum.filter(fn {_hash, group} -> length(group) >= 2 end)
    |> Enum.map(fn {_hash, group} ->
      group
      |> Enum.sort_by(&{&1.file, &1.line, &1.mass, Map.get(&1, :fragment_id)})
      |> Clone.from_fragments(type)
    end)
  end

  @spec attach_suggestion(Clone.t()) :: Clone.t()
  def attach_suggestion(clone) do
    case Suggestion.suggest(clone) do
      nil -> clone
      suggestion -> %{clone | suggestion: suggestion}
    end
  end

  defp expand_path(path) do
    cond do
      File.dir?(path) ->
        Path.wildcard(Path.join(path, "**/*.{ex,exs}"))

      String.contains?(path, "*") ->
        Path.wildcard(path)

      File.regular?(path) ->
        [path]

      true ->
        []
    end
  end

  @doc false
  @spec parse_with_timeout(String.t(), String.t(), pos_integer()) ::
          {:ok, Macro.t()} | :error
  def parse_with_timeout(source, file, timeout) do
    task =
      Task.async(fn ->
        try do
          Code.string_to_quoted(source, line: 1, columns: true, file: file)
        catch
          kind, reason -> {:failed, kind, reason, __STACKTRACE__}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task) do
      {:ok, {:ok, ast}} -> {:ok, ast}
      {:ok, {:failed, kind, reason, stack}} -> :erlang.raise(kind, reason, stack)
      _ -> :error
    end
  end
end
