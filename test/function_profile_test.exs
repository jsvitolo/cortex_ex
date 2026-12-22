defmodule CortexEx.FunctionProfileTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  @compile {:no_warn_undefined, :trace}

  defmodule Work do
    def outer(n), do: tail(n) + tail(n)
    def tail(n), do: inner(n)
    def inner(n), do: Enum.sum(Enum.to_list(1..n))
    def secret(_arg), do: "secret-result"
  end

  setup do
    pid =
      spawn(fn ->
        receive do
          :go ->
            Work.outer(4000)
            Work.secret("secret-argument")
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)

    args = %{
      "pid" => inspect(pid),
      "reason" => "INC-52",
      "module" => inspect(Work),
      "duration_ms" => 1000
    }

    %{pid: pid, args: args}
  end

  test "module and exact function scope are strict and passive sampling stays separate", %{
    args: args
  } do
    for change <- [
          %{"function" => "inner"},
          %{"arity" => 1},
          %{"function" => nil, "arity" => nil},
          %{"module" => "_"},
          %{"limit" => 0},
          %{"function" => "_", "arity" => 1}
        ] do
      assert {:error, _} = Tools.call("profile_functions", Map.merge(args, change))
    end

    assert {:error, _} = Tools.call("profile_functions", Map.delete(args, "module"))
    assert {:error, _} = Tools.call("trace_calls", args)
    assert {:error, _} = Tools.call("profile", args)
  end

  if Code.ensure_loaded?(:trace) do
    defp capture(pid, args) do
      task = Task.async(fn -> Tools.call("profile_functions", args) end)
      wait_for_session(pid, 100)
      send(pid, :go)
      assert {:ok, json} = Task.await(task)
      refute json =~ "secret-"
      Jason.decode!(json)
    end

    defp wait_for_session(_, 0), do: flunk("profile not active")

    defp wait_for_session(pid, n) do
      unless Enum.any?(:trace.session_info(pid), &match?({:cortex_function_profile, _}, &1)) do
        Process.sleep(5)
        wait_for_session(pid, n - 1)
      end
    end

    test "preserves sibling relationships across tail calls and reads per-function counters", %{
      pid: pid,
      args: args
    } do
      other = :trace.session_create(:independent_profile, self(), [])

      try do
        :trace.function(other, {Work, :inner, 1}, true, [:local])
        :trace.process(other, pid, true, [:call, :arity])
        result = capture(pid, args)
        assert result["stop"] == "process_exit"
        assert result["count"] == 6
        assert Enum.map(result["call_tree"], & &1["parent_id"]) == [nil, 1, 2, 1, 4, nil]
        assert Enum.map(result["call_tree"], & &1["id"]) == Enum.to_list(1..6)
        inner = Enum.find(result["functions"], &String.ends_with?(&1["function"], "inner/1"))
        assert inner["calls"] == 2
        assert is_integer(inner["own_time_us"])
        assert inner["allocated_words"] > 0 and is_integer(inner["allocated_words"])
        assert_receive {:trace, ^pid, :call, {Work, :inner, 1}}
        refute Enum.any?(:trace.session_info(:all), &match?({:cortex_function_profile, _}, &1))
      after
        :trace.session_destroy(other)
      end
    end

    test "exact scope excludes other functions", %{pid: pid, args: args} do
      result = capture(pid, Map.merge(args, %{"function" => "inner", "arity" => 1}))
      assert [%{"calls" => 2}] = result["functions"]
      assert Enum.map(result["call_tree"], & &1["parent_id"]) == [nil, nil]
    end

    test "limits the tree and never mixes totals from different call counts", %{
      pid: pid,
      args: args
    } do
      result = capture(pid, Map.merge(args, %{"function" => "inner", "arity" => 1, "limit" => 1}))
      assert result["stop"] == "limit"
      assert result["count"] == 1

      assert [
               %{
                 "calls" => 1,
                 "complete" => false,
                 "own_time_us" => nil,
                 "allocated_words" => nil
               }
             ] = result["functions"]
    end

    test "an idle profile expires and removes its session", %{pid: pid, args: args} do
      assert {:ok, json} = Tools.call("profile_functions", %{args | "duration_ms" => 50})
      assert %{"stop" => "duration", "call_tree" => [], "functions" => []} = Jason.decode!(json)
      refute Enum.any?(:trace.session_info(pid), &match?({:cortex_function_profile, _}, &1))
    end
  else
    test "requires isolated sessions", %{args: args} do
      assert {:error, "Isolated profiling" <> _} = Tools.call("profile_functions", args)
    end
  end
end
