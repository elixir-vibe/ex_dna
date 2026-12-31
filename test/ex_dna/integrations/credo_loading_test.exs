defmodule ExDNA.CredoLoadingTest do
  use Credo.Test.Case, async: false

  test "Credo ASTs are fetched inside fingerprint workers rather than the check process" do
    Application.ensure_all_started(:credo)

    files = [
      to_source_file("defmodule A, do: def(foo(x), do: x)", "load_a.ex"),
      to_source_file("defmodule B, do: def(bar(x), do: x)", "load_b.ex")
    ]

    owner = self()
    tracer = spawn(fn -> collect_calls([]) end)
    :erlang.trace_pattern({Credo.SourceFile, :ast, 1}, true, [:local])
    :erlang.trace(owner, true, [:call, :set_on_spawn, {:tracer, tracer}])

    try do
      assert run_check(files, ExDNA.Credo, paths: [], min_mass: 100_000) == []
      ref = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^ref}
      send(tracer, {:calls, owner})
      assert_receive {:calls, calls}
      assert length(calls) == 2
      assert Enum.all?(calls, fn pid -> pid != owner end)
    after
      :erlang.trace(owner, false, [:call, :set_on_spawn])
      :erlang.trace_pattern({Credo.SourceFile, :ast, 1}, false, [:local])
      Process.exit(tracer, :kill)
    end
  end

  defp collect_calls(calls) do
    receive do
      {:trace, pid, :call, {Credo.SourceFile, :ast, _}} -> collect_calls([pid | calls])
      {:calls, owner} -> send(owner, {:calls, calls})
    end
  end
end
