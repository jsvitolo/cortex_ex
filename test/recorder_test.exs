defmodule CortexEx.RecorderTest do
  use ExUnit.Case

  alias CortexEx.Recorder
  alias CortexEx.MCP.Tools

  @reader {:member, %{write: false, read_data: false}}

  setup do
    on_exit(fn ->
      Supervisor.terminate_child(CortexEx.Supervisor, Recorder)
      Supervisor.restart_child(CortexEx.Supervisor, Recorder)
    end)
  end

  defp call(name, args \\ %{}) do
    assert {:ok, json} = Tools.call(name, args)
    Jason.decode!(json)
  end

  defp tick do
    timer = :sys.get_state(Recorder).timer
    :erlang.cancel_timer(timer)
    send(Recorder, {:timeout, timer, :sample})
    :sys.get_state(Recorder)
  end

  test "disabled by default, control requires write and history is read only" do
    assert %{"running" => false, "samples" => 0} = call("record")
    assert {:error, {:forbidden, :write}} = Tools.call("record", %{"action" => "start"}, @reader)
    assert {:ok, _} = Tools.call("history", %{}, @reader)
    assert %{"samples" => []} = call("history")
    assert {:error, _} = Tools.call("snapshot", %{})
    assert {:error, _} = Tools.call("wait_for_problem", %{})
    refute Map.has_key?(call("diagnose", %{"quick" => true}), "history")
  end

  test "manual samples respect the collection budget without starting the timer" do
    sample = call("record", %{"action" => "capture"})["sample"]
    assert call("record", %{"action" => "capture"})["sample"] == sample
    assert %{"running" => false, "samples" => 1} = call("record")
    assert call("snapshot")["sample"] == sample
    assert %{"samples" => 1} = call("record", %{"action" => "start"})
    ref = :gen_server.send_request(Recorder, {:wait, 2000})
    call("record", %{"action" => "stop"})
    assert {:reply, %{status: :stopped}} = :gen_server.receive_response(ref, 1000)
  end

  test "invalid MCP options are rejected" do
    for {name, args} <- [
          {"history", %{"limit" => 61}},
          {"record", %{"action" => "reset"}},
          {"snapshot", %{"id" => nil}},
          {"wait_for_problem", %{"timeout_ms" => 0}},
          {"history", %{"raw" => true}},
          {"snapshot", []}
        ] do
      assert {:error, msg} = Tools.call(name, args)
      assert is_binary(msg)
    end
  end

  test "start is idempotent, stop preserves history and ignores stale timers" do
    for _ <- 1..2,
        do: assert(%{"running" => true, "samples" => 1} = call("record", %{"action" => "start"}))

    ref = :sys.get_state(Recorder).timer
    assert %{"running" => false} = call("record", %{"action" => "stop"})
    send(Recorder, {:timeout, ref, :sample})
    assert %{"samples" => [_]} = call("history")
  end

  test "snapshots compare retained IDs, history limits results and diagnose gets trends" do
    call("record", %{"action" => "start"})
    first = call("snapshot")["sample"]
    tick()
    tick()
    last = call("snapshot", %{"from_id" => first["id"]})

    assert last["trend"]["delta"]["memory_bytes"] ==
             last["sample"]["metrics"]["memory_bytes"] - first["metrics"]["memory_bytes"]

    assert call("snapshot", %{"id" => first["id"]})["sample"] == first

    assert {:error, _} =
             Tools.call("snapshot", %{"id" => first["id"], "from_id" => last["sample"]["id"]})

    assert %{"samples" => [a, b]} = call("history", %{"limit" => 2})
    assert first["id"] < a["id"] and a["id"] < b["id"]
    assert call("diagnose", %{"quick" => true})["history"] == last["trend"]
  end

  test "capacity and monotonic expiry evict old samples" do
    :sys.replace_state(Recorder, &%{&1 | capacity: 2})
    call("record", %{"action" => "start"})
    first = call("snapshot")["sample"]
    tick()
    tick()
    assert {:error, _} = Tools.call("snapshot", %{"id" => first["id"]})
    assert length(call("history")["samples"]) == 2

    :sys.replace_state(Recorder, fn state ->
      for {id, at, item} <- :ets.tab2list(state.table),
          do: :ets.insert(state.table, {id, at - state.retention - 1, item})

      state
    end)

    assert call("history")["samples"] == []
  end

  test "a new backlog wakes waiters without retaining payloads or re-reporting the baseline" do
    call("record", %{"action" => "start"})
    ref = :gen_server.send_request(Recorder, {:wait, 2000})
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    for _ <- 1..501, do: send(pid, "sensitive-payload")
    tick()
    assert {:reply, %{status: :problem, alerts: alerts}} = :gen_server.receive_response(ref, 1000)
    assert :long_mailbox in alerts
    assert {:ok, json} = Tools.call("snapshot", %{}, @reader)
    refute json =~ "sensitive-payload"
    assert Enum.any?(Jason.decode!(json)["sample"]["top_processes"], &(&1["pid"] == inspect(pid)))

    assert %{"status" => "timeout", "baseline" => baseline} =
             call("wait_for_problem", %{"timeout_ms" => 10})

    assert "long_mailbox" in baseline
  end
end
