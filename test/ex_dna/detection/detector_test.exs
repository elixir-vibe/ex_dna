defmodule ExDNA.Detection.DetectorTest do
  use ExUnit.Case, async: true

  alias ExDNA.Config
  alias ExDNA.Detection.Detector

  setup do
    dir = Path.join(System.tmp_dir!(), "ex_dna_test_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp write_fixture(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  describe "run/1" do
    test "detects exact duplicates across files", %{dir: dir} do
      write_fixture(dir, "a.ex", """
      defmodule A do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      write_fixture(dir, "b.ex", """
      defmodule B do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {clones, _} = Detector.run(config)

      assert clones != []

      clone = List.first(clones)
      files = Enum.map(clone.fragments, & &1.file) |> Enum.sort()
      assert length(files) == 2
    end

    test "prunes nested pipe-chain clones", %{dir: dir} do
      write_fixture(dir, "pipe_a.ex", """
      defmodule PipeA do
        def process(items) do
          items
          |> Enum.map(fn x -> {x, x * 2, x + 10} end)
          |> Enum.filter(fn {a, b, c} -> a > 0 and b < 100 and c != 7 end)
          |> Enum.reduce(%{}, fn {a, b, c}, acc -> Map.put(acc, a, {b, c}) end)
          |> Map.values()
          |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "pipe_b.ex", """
      defmodule PipeB do
        def process(items) do
          items
          |> Enum.map(fn x -> {x, x * 2, x + 10} end)
          |> Enum.filter(fn {a, b, c} -> a > 0 and b < 100 and c != 7 end)
          |> Enum.reduce(%{}, fn {a, b, c}, acc -> Map.put(acc, a, {b, c}) end)
          |> Map.values()
          |> Enum.sort()
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 30, reporters: [])
      {clones, _} = Detector.run(config)

      assert Enum.map(clones, & &1.mass) == [58]
      assert Enum.all?(hd(clones).fragments, &(&1.line == 2))
    end

    test "detects duplicates with renamed variables", %{dir: dir} do
      write_fixture(dir, "c.ex", """
      defmodule C do
        def transform(items) do
          items
          |> Enum.map(fn item -> item * 2 end)
          |> Enum.filter(fn item -> item > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      write_fixture(dir, "d.ex", """
      defmodule D do
        def transform(values) do
          values
          |> Enum.map(fn value -> value * 2 end)
          |> Enum.filter(fn value -> value > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 20, reporters: [])
      {clones, _} = Detector.run(config)

      assert Enum.any?(clones, &(&1.type == :type_ii))
      refute Enum.any?(clones, &(&1.type == :type_i))
    end

    test "labels changed-literal duplicates as type II in abstract mode", %{dir: dir} do
      write_fixture(dir, "literal_a.ex", """
      defmodule LiteralA do
        def transform(items) do
          items
          |> Enum.map(fn item -> {item, item * 2, item + 10} end)
          |> Enum.filter(fn {a, b, c} -> a > 0 and b < 100 and c != 7 end)
          |> Enum.reduce(%{}, fn {a, b, c}, acc -> Map.put(acc, a, {b, c}) end)
          |> Map.values()
          |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "literal_b.ex", """
      defmodule LiteralB do
        def transform(items) do
          items
          |> Enum.map(fn item -> {item, item * 2, item + 99} end)
          |> Enum.filter(fn {a, b, c} -> a > 1 and b < 200 and c != 5 end)
          |> Enum.reduce(%{}, fn {a, b, c}, acc -> Map.put(acc, a, {b, c}) end)
          |> Map.values()
          |> Enum.sort()
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 30, reporters: [], literal_mode: :abstract)
      {clones, _} = Detector.run(config)

      assert Enum.map(clones, & &1.type) == [:type_ii]
    end

    test "returns empty list for unique code", %{dir: dir} do
      write_fixture(dir, "unique_a.ex", """
      defmodule UniqueA do
        def foo(x), do: x + 1
      end
      """)

      write_fixture(dir, "unique_b.ex", """
      defmodule UniqueB do
        def bar(x, y), do: x * y - 3
      end
      """)

      config = Config.new(paths: [dir], min_mass: 10, reporters: [])
      {clones, _} = Detector.run(config)

      assert clones == []
    end

    test "respects ignore patterns", %{dir: dir} do
      write_fixture(dir, "keep.ex", """
      defmodule Keep do
        def process(data) do
          data |> Enum.map(fn x -> x * 2 end) |> Enum.filter(fn x -> x > 10 end) |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "skip.ex", """
      defmodule Skip do
        def process(data) do
          data |> Enum.map(fn x -> x * 2 end) |> Enum.filter(fn x -> x > 10 end) |> Enum.sort()
        end
      end
      """)

      config =
        Config.new(
          paths: [dir],
          min_mass: 5,
          ignore: [Path.join(dir, "skip.ex")],
          reporters: []
        )

      {clones, _} = Detector.run(config)
      assert clones == []
    end

    test "respects min_occurrences", %{dir: dir} do
      write_fixture(dir, "a.ex", """
      defmodule A do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end

        def cloned_only_twice(data) do
          data
          |> Enum.map(fn x -> x * 4 end)
          |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "b.ex", """
      defmodule B do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end

        def cloned_only_twice(data) do
          data
          |> Enum.map(fn x -> x * 4 end)
          |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "c.ex", """
      defmodule C do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [], min_occurrences: 3)
      {clones, _} = Detector.run(config)

      fragments = Enum.map(clones, &length(&1.fragments))
      assert fragments == [3], "should only detect non-nested clones with 3 repetitions or more"
    end

    test "reports real-world controller clones with differing callees without suggesting extraction",
         %{
           dir: dir
         } do
      write_fixture(dir, "controllers.ex", """
      defmodule PermissionController do
        def update(conn, %{\"id\" => id, \"permission\" => permission_params}) do
          permission = Permission.get_permission!(id)

          case Permission.update_permission(permission, permission_params) do
            {:ok, permission} ->
              conn
              |> put_flash(:info, \"Permission updated successfully.\")
              |> redirect(to: Routes.permission_path(conn, :show, permission))

            {:error, %Ecto.Changeset{} = changeset} ->
              render(conn, \"edit.html\", permission: permission, changeset: changeset)
          end
        end
      end

      defmodule AppController do
        def update(conn, %{\"id\" => id, \"app\" => app_params}) do
          app = App.get_app!(id)

          case App.update_app(app, app_params) do
            {:ok, app} ->
              conn
              |> put_flash(:info, \"App updated successfully.\")
              |> redirect(to: Routes.app_path(conn, :show, app))

            {:error, %Ecto.Changeset{} = changeset} ->
              render(conn, \"edit.html\", app: app, changeset: changeset)
          end
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 8, min_similarity: 0.85, reporters: [])
      {clones, _} = Detector.run(config)

      assert Enum.any?(clones, fn clone ->
               clone.type == :type_iii and clone.suggestion == nil
             end)
    end

    test "detects duplicates within the same file", %{dir: dir} do
      write_fixture(dir, "same_file.ex", """
      defmodule SameFile do
        def foo(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end

        def bar(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {clones, _} = Detector.run(config)

      assert clones != []
    end

    test "detects pipe vs nested call when normalize_pipes is enabled", %{dir: dir} do
      write_fixture(dir, "piped.ex", """
      defmodule Piped do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      write_fixture(dir, "nested.ex", """
      defmodule Nested do
        def process(data) do
          Enum.take(Enum.sort(Enum.filter(Enum.map(data, fn x -> x * 2 end), fn x -> x > 10 end)), 5)
        end
      end
      """)

      config_without =
        Config.new(paths: [dir], min_mass: 5, reporters: [], normalize_pipes: false)

      {clones_without, _} = Detector.run(config_without)
      pipe_body_clones = Enum.filter(clones_without, fn c -> c.mass >= 15 end)

      config_with = Config.new(paths: [dir], min_mass: 5, reporters: [], normalize_pipes: true)
      {clones_with, _} = Detector.run(config_with)
      pipe_body_clones_with = Enum.filter(clones_with, fn c -> c.mass >= 15 end)

      assert length(pipe_body_clones_with) > length(pipe_body_clones)
    end

    test "excludes specified macros from detection", %{dir: dir} do
      write_fixture(dir, "schema_a.ex", """
      defmodule SchemaA do
        use Ecto.Schema

        schema "users" do
          field :name, :string
          field :email, :string
          field :age, :integer
        end
      end
      """)

      write_fixture(dir, "schema_b.ex", """
      defmodule SchemaB do
        use Ecto.Schema

        schema "admins" do
          field :name, :string
          field :email, :string
          field :age, :integer
        end
      end
      """)

      config_without =
        Config.new(paths: [dir], min_mass: 3, reporters: [], excluded_macros: [])

      {clones_without, _} = Detector.run(config_without)

      schema_clones =
        Enum.filter(clones_without, fn c ->
          Enum.any?(c.source_snippets, &String.contains?(&1, "field"))
        end)

      config_with =
        Config.new(paths: [dir], min_mass: 3, reporters: [], excluded_macros: [:schema, :field])

      {clones_with, _} = Detector.run(config_with)

      field_clones_with =
        Enum.filter(clones_with, fn c ->
          Enum.any?(c.fragments, fn f -> match?({:field, _, _}, f.ast) end)
        end)

      assert schema_clones != []
      assert field_clones_with == []
    end

    test "handles parse errors gracefully", %{dir: dir} do
      write_fixture(dir, "broken.ex", """
      defmodule Broken do
        def foo(
      end
      """)

      write_fixture(dir, "good.ex", """
      defmodule Good do
        def process(data), do: data
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {clones, _} = Detector.run(config)

      assert is_list(clones)
    end

    test "skips defs targeted by suppression comments", %{dir: dir} do
      write_fixture(dir, "clone_a.ex", """
      defmodule CloneA do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      write_fixture(dir, "clone_b.ex", """
      defmodule CloneB do
        # ex_dna:disable-for-next-line
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
          |> Enum.take(5)
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {clones, _} = Detector.run(config)

      # The suppressed def in CloneB should not produce fragments,
      # so no clone pair at the `def process` level should be found.
      process_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(c.fragments, fn f ->
            case f.ast do
              {:def, _, [{:process, _, _} | _]} -> true
              _ -> false
            end
          end)
        end)

      assert process_clones == []
    end

    test "detects near-miss clones with min_similarity < 1.0", %{dir: dir} do
      write_fixture(dir, "near_a.ex", """
      defmodule NearA do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "near_b.ex", """
      defmodule NearB do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.take(5)
        end
      end
      """)

      config_exact = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {exact_clones, _} = Detector.run(config_exact)

      config_fuzzy = Config.new(paths: [dir], min_mass: 5, min_similarity: 0.7, reporters: [])
      {fuzzy_clones, _} = Detector.run(config_fuzzy)

      type_iii = Enum.filter(fuzzy_clones, &(&1.type == :type_iii))
      exact_only = Enum.filter(exact_clones, &(&1.type == :type_i))

      assert length(fuzzy_clones) >= length(exact_only)
      assert type_iii != []
    end

    test "keeps Type-III clone groups that satisfy min_occurrences", %{dir: dir} do
      write_fixture(dir, "near_a.ex", """
      defmodule NearA do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "near_b.ex", """
      defmodule NearB do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.take(5)
        end
      end
      """)

      write_fixture(dir, "near_c.ex", """
      defmodule NearC do
        def process(data) do
          data
          |> Enum.map(fn x -> x * 2 end)
          |> Enum.filter(fn x -> x > 10 end)
          |> Enum.reverse()
        end
      end
      """)

      config =
        Config.new(
          paths: [dir],
          min_mass: 5,
          min_similarity: 0.7,
          min_occurrences: 3,
          reporters: []
        )

      {clones, _} = Detector.run(config)

      assert Enum.any?(clones, fn clone ->
               clone.type == :type_iii and length(clone.fragments) == 3
             end)
    end

    test "detects duplicated multi-clause functions across files", %{dir: dir} do
      write_fixture(dir, "cache.ex", """
      defmodule Cache do
        defp format_bytes(bytes) when bytes < 1024, do: "\#{bytes} B"
        defp format_bytes(bytes) when bytes < 1_048_576, do: "\#{Float.round(bytes / 1024, 1)} KB"
        defp format_bytes(bytes), do: "\#{Float.round(bytes / 1_048_576, 1)} MB"
      end
      """)

      write_fixture(dir, "size.ex", """
      defmodule Size do
        defp format_bytes(bytes) when bytes < 1024, do: "\#{bytes} B"
        defp format_bytes(bytes) when bytes < 1_048_576, do: "\#{Float.round(bytes / 1024, 1)} KB"
        defp format_bytes(bytes), do: "\#{Float.round(bytes / 1_048_576, 1)} MB"
      end
      """)

      config = Config.new(paths: [dir], min_mass: 30, reporters: [])
      {clones, _} = Detector.run(config)

      format_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(
            c.source_snippets,
            &String.contains?(&1, "format_bytes")
          )
        end)

      assert length(format_clones) == 1
      clone = hd(format_clones)
      assert clone.mass >= 30
      assert length(clone.fragments) == 2

      files = Enum.map(clone.fragments, & &1.file) |> Enum.sort()
      assert Enum.any?(files, &String.ends_with?(&1, "cache.ex"))
      assert Enum.any?(files, &String.ends_with?(&1, "size.ex"))

      snippet = hd(clone.source_snippets)
      refute String.contains?(snippet, "__ex_dna_grouped_def__")
      assert String.contains?(snippet, "format_bytes")
    end

    test "detects multi-clause duplicates with renamed variables", %{dir: dir} do
      write_fixture(dir, "a.ex", """
      defmodule A do
        defp convert(val) when val < 100, do: val
        defp convert(val) when val < 10000, do: val / 100
        defp convert(val), do: val / 10000
      end
      """)

      write_fixture(dir, "b.ex", """
      defmodule B do
        defp convert(amount) when amount < 100, do: amount
        defp convert(amount) when amount < 10000, do: amount / 100
        defp convert(amount), do: amount / 10000
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {clones, _} = Detector.run(config)

      convert_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(c.source_snippets, &String.contains?(&1, "convert"))
        end)

      grouped_clone =
        Enum.find(convert_clones, fn c -> c.mass > 20 end)

      assert grouped_clone != nil
      assert length(grouped_clone.fragments) == 2
    end

    test "does not report line-0 __block__ clones for modules with same-named functions", %{
      dir: dir
    } do
      write_fixture(dir, "a.ex", """
      defmodule A do
        def process(x) do
          x
          |> Enum.map(fn item -> item.name end)
          |> Enum.filter(fn item -> item != nil end)
          |> Enum.sort()
        end

        def transform(y) do
          y
          |> Enum.map(fn item -> item.age end)
          |> Enum.filter(fn item -> item > 0 end)
          |> Enum.sort()
        end
      end
      """)

      write_fixture(dir, "b.ex", """
      defmodule B do
        def process(a) do
          a
          |> Enum.map(fn item -> item.name end)
          |> Enum.filter(fn item -> item != nil end)
          |> Enum.sort()
        end

        def transform(b) do
          b
          |> Enum.map(fn item -> item.age end)
          |> Enum.filter(fn item -> item > 0 end)
          |> Enum.sort()
        end
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {clones, _} = Detector.run(config)

      line0_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(c.fragments, fn f -> f.line == 0 end)
        end)

      assert line0_clones == []
      assert clones != []
    end

    test "does not group non-consecutive clauses as a single clone", %{dir: dir} do
      write_fixture(dir, "split_a.ex", """
      defmodule SplitA do
        defp foo(:a), do: 1
        defp bar(x), do: x * 2
        defp foo(:b), do: 2
      end
      """)

      write_fixture(dir, "split_b.ex", """
      defmodule SplitB do
        defp foo(:a), do: 1
        defp bar(x), do: x * 2
        defp foo(:b), do: 2
      end
      """)

      config = Config.new(paths: [dir], min_mass: 5, reporters: [])
      {clones, _} = Detector.run(config)

      grouped_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(c.fragments, fn f ->
            match?({:__ex_dna_grouped_def__, _, _}, f.ast)
          end)
        end)

      assert grouped_clones == []
    end

    test "detects duplicate module attributes across files", %{dir: dir} do
      write_fixture(dir, "config_a.ex", """
      defmodule ConfigA do
        @extensions [".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".json"]

        def process(data), do: data
      end
      """)

      write_fixture(dir, "config_b.ex", """
      defmodule ConfigB do
        @extensions [".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".json"]

        def transform(data), do: data
      end
      """)

      config = Config.new(paths: [dir], min_mass: 3, reporters: [])
      {clones, _} = Detector.run(config)

      attr_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(c.fragments, fn f -> match?({:@, _, [{:extensions, _, _}]}, f.ast) end)
        end)

      assert length(attr_clones) == 1
      assert length(hd(attr_clones).fragments) == 2
    end

    test "ignores documentation attributes but detects custom ones", %{dir: dir} do
      write_fixture(dir, "doc_a.ex", """
      defmodule DocA do
        @moduledoc "Same module doc across files"
        @custom_config %{timeout: 5000, retries: 3, backoff: :exponential}

        def process(data), do: data
      end
      """)

      write_fixture(dir, "doc_b.ex", """
      defmodule DocB do
        @moduledoc "Same module doc across files"
        @custom_config %{timeout: 5000, retries: 3, backoff: :exponential}

        def transform(data), do: data
      end
      """)

      config = Config.new(paths: [dir], min_mass: 3, reporters: [])
      {clones, _} = Detector.run(config)

      moduledoc_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(c.fragments, fn f -> match?({:@, _, [{:moduledoc, _, _}]}, f.ast) end)
        end)

      custom_clones =
        Enum.filter(clones, fn c ->
          Enum.any?(c.fragments, fn f -> match?({:@, _, [{:custom_config, _, _}]}, f.ast) end)
        end)

      assert moduledoc_clones == []
      assert length(custom_clones) == 1
    end
  end

  describe "per-file failure isolation" do
    import ExUnit.CaptureIO

    @dup_a """
    defmodule IsoA do
      def process(data) do
        data
        |> Enum.map(fn x -> x * 2 end)
        |> Enum.filter(fn x -> x > 10 end)
        |> Enum.sort()
        |> Enum.take(5)
      end
    end
    """

    @dup_b """
    defmodule IsoB do
      def process(data) do
        data
        |> Enum.map(fn x -> x * 2 end)
        |> Enum.filter(fn x -> x > 10 end)
        |> Enum.sort()
        |> Enum.take(5)
      end
    end
    """

    defp pairs_with_missing_source do
      ast = Code.string_to_quoted!(@dup_a, columns: true)

      [
        {"iso_a.ex", ast, @dup_a},
        {"iso_b.ex", Code.string_to_quoted!(@dup_b, columns: true), @dup_b},
        {"broken.ex", ast, nil}
      ]
    end

    test "on_error: :warn skips the failing file, warns, and keeps the other results" do
      config = Config.new(paths: [], reporters: [], min_mass: 5, on_error: :warn)

      {{clones, files_analyzed}, output} =
        with_io(:stderr, fn -> Detector.run(config, pairs_with_missing_source()) end)

      assert output =~ "warning: ExDNA skipped broken.ex"
      assert output =~ "FunctionClauseError"
      assert files_analyzed == 3
      assert clones != []

      files = clones |> Enum.flat_map(& &1.fragments) |> Enum.map(& &1.file) |> Enum.uniq()
      assert Enum.sort(files) == ["iso_a.ex", "iso_b.ex"]
    end

    test "on_error: :raise raises an AnalysisError naming the file" do
      config = Config.new(paths: [], reporters: [], min_mass: 5, on_error: :raise)

      error =
        assert_raise ExDNA.Detection.AnalysisError, fn ->
          Detector.run(config, pairs_with_missing_source())
        end

      assert error.file == "broken.ex"
      assert Exception.message(error) =~ "ExDNA failed to analyze broken.ex"
      assert Exception.message(error) =~ "FunctionClauseError"
    end

    test "parser crashes follow the per-file error policy", %{dir: dir} do
      write_fixture(dir, "a.ex", @dup_a)
      write_fixture(dir, "b.ex", @dup_b)
      bad = write_fixture(dir, "bad.ex", <<255>>)
      config = Config.new(paths: [dir], min_mass: 5)
      assert {{[_ | _], 2}, warning} = with_io(:stderr, fn -> Detector.run(config) end)
      assert warning =~ bad

      assert_raise ExDNA.Detection.AnalysisError, ~r/bad\.ex/, fn ->
        Detector.run(%{config | on_error: :raise})
      end
    end

    test "a file whose parse exceeds parse_timeout is excluded", %{dir: dir} do
      big =
        "defmodule Big do\n" <>
          Enum.map_join(1..5000, "\n", &"  def f(#{&1}), do: #{&1}") <>
          "\nend\n"

      write_fixture(dir, "big.ex", big)
      assert {:ok, _} = Code.string_to_quoted(big)
      assert {[], 0} = Detector.run(Config.new(paths: [dir], parse_timeout: 1))
    end
  end
end
