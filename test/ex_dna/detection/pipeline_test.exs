defmodule ExDNA.Detection.PipelineTest do
  use ExUnit.Case, async: true

  alias ExDNA.AST.Fingerprint
  alias ExDNA.Config
  alias ExDNA.Detection.Pipeline

  @source """
  defmodule Example do
    @moduledoc "ignored"
    @custom :value
    def run(x), do: outer(inner(x))
    def run(:other), do: outer(inner(:other))
    def next(x), do: outer(inner(x))
    schema(:things, do: field(:name, :string))
  end
  """

  test "compact records preserve hashes and recovery identities without AST or child hashes" do
    ast = Code.string_to_quoted!(@source)
    rich = Fingerprint.fragments(ast, "example.ex", 3)

    compact =
      Fingerprint.fragments(ast, "example.ex", 3, include_ast: false, include_sub_hashes: false)

    assert compact == Enum.map(rich, &Map.drop(&1, [:ast, :sub_hashes]))
    assert Enum.map(compact, & &1.fragment_id) == Enum.to_list(0..(length(compact) - 1))
    assert Enum.any?(rich, &match?({:__block__, [], _}, &1.ast))
    assert Enum.any?(compact, &(&1.line_range == {4, 4}))
    assert Enum.any?(compact, &(&1.line_range == {4, 6}))
  end

  test "AST and child hash payloads can be selected independently" do
    ast = Code.string_to_quoted!(@source)

    for {ast?, hashes?} <- [{true, false}, {false, true}] do
      fragments =
        Fingerprint.fragments(ast, "example.ex", 3,
          include_ast: ast?,
          include_sub_hashes: hashes?
        )

      assert fragments != []
      assert Enum.all?(fragments, &(Map.has_key?(&1, :ast) == ast?))
      assert Enum.all?(fragments, &(Map.has_key?(&1, :sub_hashes) == hashes?))
    end

    assert Fingerprint.fragments(ast, "example.ex", 100_000, include_ast: false) == []
  end

  test "pipeline payload options preserve suppression, grouped clauses and exclusions" do
    source = @source <> "\n# ex_dna:disable-next-line\nignored(one(two(three())))\n"
    config = Config.new(min_mass: 3, excluded_macros: [:schema])
    ast = Code.string_to_quoted!(source)
    rich = Pipeline.fingerprint_ast(ast, "example.ex", config, source)

    compact =
      Pipeline.fingerprint_ast(ast, "example.ex", config, source,
        include_ast: false,
        include_sub_hashes: false
      )

    assert compact == Enum.map(rich, &Map.drop(&1, [:ast, :sub_hashes]))
    assert Enum.any?(rich, &match?({:__ex_dna_grouped_def__, _, _}, &1.ast))
    refute Enum.any?(rich, &match?({:schema, _, _}, &1.ast))
    refute Enum.any?(rich, &match?({:@, _, [{:moduledoc, _, _}]}, &1.ast))
  end
end
