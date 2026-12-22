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
          {"history", %{"repo" => " "}},
          {"history", %{"repo" => nil}},
          {"history", %{"partition" => 0}},
          {"history", %{"repo" => "MyApp.Repo", "partition" => -1}},
          {"history", %{"repo" => "MyApp.Repo", "partition" => 1.5}},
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

  test "history tracks ETS metadata, never rows, and snapshot compares the same table" do
    table = :ets.new(:history_cache, [:set, :private])
    for i <- 1..30_000, do: :ets.insert(table, {i, "sensitive-ets-value", i, i, i})
    call("record", %{"action" => "start"})
    first = call("snapshot")["sample"]
    :ets.insert(table, {:new, "sensitive-ets-value"})
    tick()
    assert {:ok, json} = Tools.call("history", %{}, @reader)
    refute json =~ "sensitive-ets-value"
    assert [a, b] = Jason.decode!(json)["samples"]

    for {sample, count} <- [{a, 30_000}, {b, 30_001}] do
      assert length(sample["ets_tables"]) <= 10

      assert Enum.any?(
               sample["ets_tables"],
               &(&1["id"] == inspect(table) and &1["size"] == count)
             )
    end

    diff = call("snapshot", %{"from_id" => first["id"]})["trend"]
    assert Enum.any?(diff["ets_deltas"], &(&1["id"] == inspect(table) and &1["size_delta"] == 1))
  end

  def handle_test_event(_, _, _, _), do: :ok

  test "only explicit watch aggregates reach the next sample" do
    call("record", %{"action" => "start"})
    Recorder.note_handler_watch(%{error: 1, throw: 0, exit: 0, config: "secret"})
    tick()
    sample = call("snapshot")["sample"]
    assert sample["handler_watch"] == %{"error" => 1, "throw" => 0, "exit" => 0, "windows" => 1}
    assert "telemetry_handler_failure" in sample["alerts"]
    tick()
    refute call("snapshot")["sample"]["handler_watch"]
  end

  test "registration growth and duplicates are visible without retaining handlers" do
    call("record", %{"action" => "start"})

    for _ <- 1..3 do
      id = make_ref()

      :ok =
        :telemetry.attach(
          id,
          [:cx_recorder, :handler],
          &__MODULE__.handle_test_event/4,
          "secret-configuration"
        )

      on_exit(fn -> :telemetry.detach(id) end)
      tick()
    end

    last = List.last(call("history")["samples"])
    assert last["telemetry_handlers"]["duplicate_groups"] >= 1
    assert "telemetry_handler_growth" in last["alerts"]
    assert "telemetry_duplicate_handler" in last["alerts"]
    refute Jason.encode!(last) =~ "secret-configuration"

    assert Enum.any?(
             call("diagnose", %{"quick" => true})["history"]["trends"],
             &(&1["type"] == "telemetry_handler_growth")
           )
  end

  test "VM settings and container metrics survive in history with fresh baselines after a stop" do
    call("record", %{"action" => "start"})
    initial = call("snapshot")["sample"]["vm_config"]
    assert initial["schedulers_online"] > 0
    assert initial["window_ms"] == nil
    Process.sleep(5)
    tick()
    latest = List.last(call("history")["samples"])
    assert latest["vm_config"]["window_ms"] > 0
    assert Map.has_key?(latest["metrics"], "throttled_periods_pct")
    assert Map.has_key?(latest["metrics"], "container_memory_pct")
    call("record", %{"action" => "stop"})
    call("record", %{"action" => "start"})
    tick()
    assert is_nil(call("snapshot")["sample"]["vm_config"]["window_ms"])
  end

  test "heap history is passive, tracks quiet PIDs and resets its window after stop" do
    assert %{"running" => false, "consecutive_samples" => 0, "top_heaps" => []} =
             call("heap_growth")

    parent = self()

    worker =
      spawn(fn ->
        data = Enum.to_list(1..300_000)
        send(parent, :allocated)

        receive do
          :read -> send(parent, data)
        end
      end)

    on_exit(fn -> Process.exit(worker, :kill) end)
    assert_receive :allocated, 1000
    call("record", %{"action" => "start"})
    assert %{"consecutive_samples" => 1, "top_heaps" => heaps} = call("heap_growth")
    assert Enum.any?(heaps, &(&1["pid"] == inspect(worker) and &1["heap_bytes"] >= 1_000_000))
    assert is_nil(call("snapshot")["sample"]["gc_pressure"])
    Process.sleep(5)
    tick()
    sample = call("snapshot")["sample"]
    assert sample["gc_pressure"]["elapsed_ms"] > 0
    assert sample["metrics"]["gc_collections"] > 0
    assert Map.has_key?(sample["metrics"], "rss_bytes")
    assert List.last(call("history")["samples"])["top_heaps"] == sample["top_heaps"]
    tick()
    tick()
    assert call("heap_growth")["consecutive_samples"] == 4
    call("record", %{"action" => "stop"})
    call("record", %{"action" => "start"})
    tick()
    assert call("heap_growth")["consecutive_samples"] == 1
    assert is_nil(call("snapshot")["sample"]["gc_pressure"])
  end

  test "reductions rank interval work, omit exited PIDs and reset across a stop" do
    parent = self()

    worker =
      spawn(fn ->
        receive do
          :work ->
            send(parent, {:done, Enum.reduce(1..300_000, 0, &+/2)})
            Process.sleep(:infinity)
        end
      end)

    on_exit(fn -> Process.exit(worker, :kill) end)
    call("record", %{"action" => "start"})
    assert call("snapshot")["sample"]["top_reductions"] == []
    send(worker, :work)
    assert_receive {:done, _}, 2000
    tick()
    [_, current] = call("history")["samples"]
    assert [top | _] = current["top_reductions"]
    assert top["pid"] == inspect(worker)
    assert top["reductions_delta"] > 0
    assert top["reductions_per_second"] > 0
    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, _, _, _}
    tick()

    refute Enum.any?(
             call("snapshot")["sample"]["top_reductions"],
             &(&1["pid"] == inspect(worker))
           )

    call("record", %{"action" => "stop"})
    call("record", %{"action" => "start"})
    tick()
    assert call("snapshot")["sample"]["top_reductions"] == []
  end

  test "hot spot windows contribute counts only while recording and are not replayed" do
    counts = %{active: 2, gc: 1, other: 0, waiting: 3, exited: 0, stacks: ["secret"]}
    Recorder.note_hot_spots(counts)
    call("record", %{"action" => "start"})
    refute call("snapshot")["sample"]["hot_spots"]
    Recorder.note_hot_spots(counts)
    Recorder.note_hot_spots(counts)
    tick()
    previous = call("snapshot")["sample"]

    assert previous["hot_spots"] == %{
             "windows" => 2,
             "active" => 4,
             "gc" => 2,
             "waiting" => 6,
             "other" => 0,
             "exited" => 0
           }

    report = call("hot_spots", %{"reason" => "INC-43", "duration_ms" => 150})
    tick()
    last = call("snapshot", %{"from_id" => previous["id"]})
    assert last["sample"]["hot_spots"] == Map.put(report["statuses"], "windows", 1)
    assert last["trend"]["hot_spots_delta"]["active"] == report["statuses"]["active"] - 4
    tick()
    refute call("snapshot")["sample"]["hot_spots"]
    Recorder.note_hot_spots(counts)
    call("record", %{"action" => "stop"})
    call("record", %{"action" => "start"})
    tick()
    refute call("snapshot")["sample"]["hot_spots"]
  end

  test "sustained mailbox growth wakes a waiter and appears in diagnose" do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    for _ <- 1..150, do: send(pid, :pending)
    call("record", %{"action" => "start"})
    ref = :gen_server.send_request(Recorder, {:wait, 2000})

    for _ <- 1..3 do
      for _ <- 1..50, do: send(pid, :pending)
      tick()
    end

    assert {:reply, %{status: :problem, alerts: alerts}} = :gen_server.receive_response(ref, 1000)
    assert :mailbox_growth in alerts
    trends = call("diagnose", %{"quick" => true})["history"]["trends"]

    assert Enum.any?(
             trends,
             &(&1["pid"] == inspect(pid) and &1["values"] == [150, 200, 250, 300])
           )
  end

  test "rising HTTP p95 is retained without request details" do
    alias CortexEx.RequestTracker
    RequestTracker.clear_requests()
    on_exit(&RequestTracker.clear_requests/0)

    for ms <- [100, 120, 140, 160] do
      RequestTracker.track_request(Plug.Test.conn(:get, "/private-request-path"), ms)
      :sys.get_state(RequestTracker)
      if ms == 100, do: call("record", %{"action" => "start"}), else: tick()
    end

    assert {:ok, json} = Tools.call("history", %{}, @reader)
    refute json =~ "private-request-path"
    trends = Jason.decode!(json)["trend"]["trends"]

    assert Enum.any?(
             trends,
             &(&1["type"] == "http_latency_growth" and &1["values"] == [100, 120, 140, 160])
           )
  end
end
