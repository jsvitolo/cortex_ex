defmodule CortexEx.SchedulerTimeTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools.Inspection
  alias CortexEx.RuntimeInspection
  alias CortexEx.RuntimeInspection.Schedulers
  @compile {:no_warn_undefined, :trace}
  @args %{"reason" => "INC-51", "duration_ms" => 80}

  test "requires bounded windows and a reason" do
    for mode <- [:scheduler_time, :long_schedules],
        args <- [
          %{},
          %{"reason" => " "},
          %{@args | "duration_ms" => 3001},
          Map.put(@args, "pid", "self")
        ] do
      assert {:error, _} = Inspection.prepare(mode, args)
    end

    for threshold <- [0, 1001, 10.5, "10"] do
      assert {:error, _} =
               Inspection.prepare(:long_schedules, Map.put(@args, "threshold_ms", threshold))
    end
  end

  test "summarizes deltas by pool including idle time and rejects resets" do
    first = %{
      {:scheduler, 1} => %{emulator: 100, gc: 100},
      {:scheduler, 2} => %{emulator: 50, gc: 50},
      {:poll, 1} => %{sleep: 1, check_io: 0}
    }

    last = %{
      {:scheduler, 1} => %{emulator: 110, gc: 100},
      {:scheduler, 2} => %{emulator: 55, gc: 55},
      {:poll, 1} => %{sleep: 10, check_io: 1}
    }

    assert {:ok, %{pools: pools}} = Schedulers.summarize(first, last, 50, true)
    assert pools.scheduler.threads == 2
    assert pools.scheduler.states.emulator.percent == 75.0
    assert pools.scheduler.states.gc.percent == 25.0
    assert pools.poll.states.check_io.percent == 10.0
    assert pools.scheduler.unavailable == [:busy_wait, :nif]
    assert {:error, _} = Schedulers.summarize(last, first, 50, true)
  end

  test "observes work and GC while preserving an existing accounting session" do
    previous = flag(true)
    on_exit(fn -> flag(previous) end)
    task = Task.async(fn -> RuntimeInspection.run(nil, 200, :scheduler_time) end)

    for _ <- 1..100 do
      Enum.sum(Enum.to_list(1..10_000))
      :erlang.garbage_collect(self())
    end

    assert {:ok, %{accounting_already_enabled: true, pools: pools}} = Task.await(task)
    assert flag(true)
    assert pools.scheduler.states.emulator.time_us > 0

    assert pools.scheduler.states.gc.time_us +
             (get_in(pools, [:scheduler, :states, :gc_fullsweep, :time_us]) || 0) > 0
  end

  test "caller cancellation releases accounting and the shared inspection lock" do
    previous = flag(false)
    on_exit(fn -> flag(previous) end)
    caller = spawn(fn -> RuntimeInspection.run(nil, 3000, :scheduler_time) end)
    initial = counters()
    wait_for(fn -> counters() != initial end)

    assert {:error, "A runtime inspection is already running"} =
             RuntimeInspection.run(nil, 50, :scheduler_time)

    Process.exit(caller, :kill)

    wait_for(fn ->
      match?(
        {:ok, %{accounting_already_enabled: false}},
        RuntimeInspection.run(nil, 50, :scheduler_time)
      )
    end)

    refute flag(false)
  end

  test "long schedules preserve the global monitor and other isolated sessions" do
    global = :erlang.system_monitor()

    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :system, 3) do
      other = :trace.session_create(:independent, self(), [])

      try do
        :ok = :trace.system(other, :long_schedule, 100)
        before = :trace.session_info(:all)

        assert {:ok, %{threshold_ms: 10, count: count, events: events}} =
                 RuntimeInspection.run(nil, 80, {:long_schedules, 10})

        assert count == length(events) and count <= 100
        assert Enum.sort(:trace.session_info(:all)) == Enum.sort(before)
      after
        :trace.session_destroy(other)
      end
    else
      assert {:error, _} = RuntimeInspection.run(nil, 80, {:long_schedules, 10})
    end

    assert :erlang.system_monitor() == global
  end

  test "stops after 100 events and ranks the longest first" do
    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :system, 3) do
      caller = self()
      task = Task.async(fn -> Schedulers.watch(2000, 10, caller) end)

      for n <- 1..101 do
        send(task.pid, {:monitor, caller, :long_schedule, [timeout: 1000 + n]})
      end

      assert {:ok, %{count: 100, limit_reached: true, events: events}} = Task.await(task)
      assert hd(events).duration_ms == 1100
      assert List.last(events).duration_ms == 1001
    end
  end

  test "events include locations and port operations without payloads" do
    pid = inspect(self())

    assert Schedulers.event(self(),
             timeout: 42,
             in: {Enum, :map, 2},
             out: :undefined,
             extra: "secret"
           ) ==
             %{pid: pid, duration_ms: 42, entered: "Enum.map/2", exited: nil}

    {:ok, port} = :gen_udp.open(0, inet_backend: :inet, ip: {127, 0, 0, 1})

    assert Schedulers.event(port, timeout: 21, port_op: :input, extra: "secret") ==
             %{port: inspect(port), duration_ms: 21, operation: :input}

    :gen_udp.close(port)
  end

  defp counters, do: Enum.sort(:erlang.statistics(:microstate_accounting))

  defp flag(value), do: :erlang.system_flag(:microstate_accounting, value)
  defp wait_for(fun, attempts \\ 100)
  defp wait_for(_, 0), do: flunk("inspection did not change state")

  defp wait_for(fun, attempts) do
    unless fun.() do
      Process.sleep(5)
      wait_for(fun, attempts - 1)
    end
  end
end
