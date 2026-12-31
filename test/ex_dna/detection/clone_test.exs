defmodule ExDNA.Detection.CloneTest do
  use ExUnit.Case, async: true

  alias ExDNA.Detection.{Clone, Filter, Pipeline}

  test "compact groups retain recovery metadata and defer snippets" do
    fragments =
      for file <- ["a.ex", "b.ex"] do
        %{hash: "shared", file: file, line: 2, mass: 10, fragment_id: 4, line_range: {2, 5}}
      end

    assert [clone] = Pipeline.find_clones(fragments, :type_i)
    assert clone.fragments == fragments
    assert clone.source_snippets == []
    assert clone.hash == "shared"
  end

  test "rich construction preserves final fragment schema and snippets" do
    ast = Code.string_to_quoted!("foo(bar(1))")

    clone =
      Clone.from_fragments(
        [
          %{
            hash: "shared",
            file: "a.ex",
            line: 1,
            mass: 3,
            ast: ast,
            line_range: {1, 1},
            fragment_id: 0
          }
        ],
        :type_i
      )

    assert clone.fragments == [%{file: "a.ex", line: 1, mass: 3, ast: ast}]
    assert clone.source_snippets == ["foo(bar(1))"]
  end

  test "group ordering is stable across worker completion order" do
    fragments =
      for file <- ["b.ex", "a.ex"] do
        %{hash: "shared", file: file, line: 2, mass: 10, fragment_id: 4, line_range: {2, 5}}
      end

    assert [clone] = Pipeline.find_clones(fragments, :type_ii)
    assert Enum.map(clone.fragments, & &1.file) == ["a.ex", "b.ex"]
  end

  test "stored ranges preserve multiline containment and disjoint clones" do
    large = compact_clone("large", 100, 2, {2, 10})
    nested = compact_clone("nested", 20, 5, {5, 7})
    disjoint = compact_clone("disjoint", 20, 12, {12, 14})
    equal = compact_clone("equal", 100, 2, {2, 10})

    assert Enum.map(Filter.prune_nested([nested, large, disjoint, equal]), & &1.hash) ==
             ["large", "equal", "disjoint"]
  end

  test "unknown ranges use positive line fallback then unknown overlap" do
    large = compact_clone("large", 100, 2, {nil, nil})
    same = compact_clone("same", 20, 2, {nil, nil})
    other = compact_clone("other", 20, 12, {nil, nil})
    unknown = compact_clone("unknown", 10, 0, {nil, nil})

    assert Enum.map(Filter.prune_nested([large, same, other, unknown]), & &1.hash) ==
             ["large", "other"]
  end

  defp compact_clone(hash, mass, line, range) do
    %Clone{
      hash: hash,
      mass: mass,
      fragments: [
        %{file: "a.ex", line: line, mass: mass, line_range: range}
      ]
    }
  end
end
