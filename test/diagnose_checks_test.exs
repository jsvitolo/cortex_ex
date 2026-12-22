defmodule CortexEx.DiagnoseChecksTest do
  use ExUnit.Case

  setup do
    CortexEx.Diagnostics.Cache.clear()
  end

  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.{Allocators, Calls, Ets, Supervisors}
  alias CortexEx.MCP.Tools

  @mib 1024 * 1024
  @vm %{
    schedulers_online: 4,
    run_queue: 0,
    limits: Map.new([:atom_table, :process_count, :port_count], &{&1, %{used: 1, limit: 100}})
  }
  @info %{
    registered_name: [],
    current_function: {Example, :handle_call, 3},
    message_queue_len: 0,
    memory: 1024,
    reductions: 0,
    at: 1000
  }

  defmodule Ping do
    use GenServer
    def init(peer), do: {:ok, peer}
    def handle_call(:peer, _from, _), do: {:reply, :ok, nil}
    def handle_call({:peer, pid}, _from, _), do: {:reply, :ok, pid}
    def handle_call(:go, _from, peer), do: {:reply, GenServer.call(peer, :back, 2_000), peer}
    def handle_call(:back, _from, peer), do: {:reply, GenServer.call(peer, :go, 2_000), peer}
  end

  defp restart_child(sup) do
    [{_, child, _, _}] = Supervisor.which_children(sup)
    Process.exit(child, :kill)

    wait_until(fn ->
      match?([{_, pid, _, _}] when pid != child, Supervisor.which_children(sup))
    end)
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not reached")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  defp restarts_finding(sup) do
    sup
    |> then(&Supervisors.collect(300, [&1]))
    |> Map.fetch!(:supervisors)
    |> Supervisors.findings()
  end

  test "a supervisor near its restart intensity is flagged, critical at the limit" do
    agent = %{id: :agent, start: {Agent, :start_link, [fn -> 0 end]}}

    inner = %{
      id: :inner,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [[agent], [strategy: :one_for_one, max_restarts: 3, max_seconds: 60]]}
    }

    {:ok, outer} = Supervisor.start_link([inner], strategy: :one_for_one)
    [{:inner, sup, :supervisor, _}] = Supervisor.which_children(outer)

    assert [] = restarts_finding(outer)
    restart_child(sup)
    assert [] = restarts_finding(outer)

    restart_child(sup)
    # Found by walking down from the outer supervisor.
    assert [{_, %{type: :supervisor_restarts, severity: :warning, evidence: evidence}}] =
             restarts_finding(outer)

    assert evidence.pid == inspect(sup)
    assert %{restarts_in_period: 2, intensity: 3, period_seconds: 60} = evidence

    restart_child(sup)
    assert [{_, %{severity: :critical}}] = restarts_finding(outer)
  end

  defmodule Fragile do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def init(_), do: {:ok, nil}
    # Any other call raises FunctionClauseError and kills the process.
    def handle_call(:ping, _from, s), do: {:reply, :pong, s}
  end

  test "a child declared as a supervisor that isn't one gets no calls" do
    spec = %{id: :fragile, type: :supervisor, start: {Fragile, :start_link, [nil]}}
    {:ok, outer} = Supervisor.start_link([spec], strategy: :one_for_one)
    [{:fragile, fragile, :supervisor, _}] = Supervisor.which_children(outer)

    assert %{checked: 1, unsupported: 1, skipped: 0} = Supervisors.collect(300, [outer])
    assert Process.alive?(fragile)
    assert [{:fragile, ^fragile, _, _}] = Supervisor.which_children(outer)
    refute Supervisors.supervisor?(fragile)
  end

  test "restarts older than the period are not counted" do
    s = %{
      pid: self(),
      name: nil,
      intensity: 3,
      period: 5,
      restarts: [100, 101],
      active_children: 1
    }

    assert [] = Supervisors.findings([s], 200)
    assert [{_, %{severity: :warning}}] = Supervisors.findings([s], 104)
  end

  test "DynamicSupervisor state and unknown states are handled" do
    {:ok, dyn} = DynamicSupervisor.start_link(strategy: :one_for_one, max_restarts: 2)
    assert {:ok, 2, 5, [], _} = Supervisors.parse_state(:sys.get_state(dyn))
    assert :error = Supervisors.parse_state({:other, 1})
    assert %{checked: 1, complete: true} = Supervisors.collect(300, [dyn])
  end

  test "many callers blocked on one process are reported with that process" do
    {:ok, agent} = Agent.start(fn -> 0 end)
    Agent.cast(agent, fn s -> Process.sleep(1_000) && s end)
    callers = for _ <- 1..10, do: spawn(fn -> Agent.get(agent, & &1, 5_000) end)
    on_exit(fn -> Enum.each([agent | callers], &Process.exit(&1, :kill)) end)

    infos = fn ->
      for pid <- callers, into: %{}, do: {pid, Map.new(Process.info(pid, [:current_location]))}
    end

    wait_until(fn -> map_size(Calls.edges(infos.())) == 10 end)
    edges = Calls.edges(infos.())
    assert Enum.all?(Map.values(edges), &(&1 == agent))

    assert [{_, %{type: :waited_on, severity: :warning, evidence: evidence}}] =
             Calls.findings(edges, edges, %{})

    assert %{waiting_callers: 10, waiting_in_both_samples: 10} = evidence
    assert evidence.pid == inspect(agent)
    assert length(evidence.callers_sample) == 5
  end

  test "processes calling each other are reported as a deadlock" do
    {:ok, a} = GenServer.start(Ping, nil)
    {:ok, b} = GenServer.start(Ping, a)
    GenServer.call(a, {:peer, b})
    trigger = spawn(fn -> GenServer.call(a, :go, 5_000) end)
    on_exit(fn -> Enum.each([a, b, trigger], &Process.exit(&1, :kill)) end)

    infos = fn ->
      for pid <- [a, b, trigger],
          into: %{},
          do: {pid, Map.new(Process.info(pid, [:current_location]))}
    end

    wait_until(fn -> map_size(Calls.edges(infos.())) == 3 end)
    edges = Calls.edges(infos.())

    assert [{_, %{type: :call_deadlock, severity: :critical, evidence: %{cycle: cycle}}}] =
             Calls.findings(edges, edges, %{})

    assert Enum.sort(Enum.map(cycle, & &1.pid)) == Enum.sort([inspect(a), inspect(b)])
    # Not confirmed by the first sample, so not reported.
    assert [] = Calls.findings(edges, %{}, %{})
  end

  test "cycles are found once, from any entry point" do
    assert [[:a, :b, :c]] = Calls.cycles(%{a: :b, b: :c, c: :a, d: :a, e: :d})
    assert [] = Calls.cycles(%{a: :b, b: :c})
  end

  test "large ETS tables report metadata and growth, never contents" do
    table = %{name: :cache, owner: self(), type: :set, size: 10, memory_bytes: 600 * @mib}

    assert [{_, %{type: :large_ets_table, severity: :critical, evidence: evidence}}] =
             Ets.findings(%{t: table}, %{t: %{table | size: 4}})

    assert %{table: ":cache", size_delta: 6} = evidence
    assert [] = Ets.findings(%{t: %{table | memory_bytes: 99 * @mib}}, nil)

    ref = :ets.new(:diagnose_probe, [:private])
    :ets.insert(ref, {:k, "secret-ets-value"})
    assert %{size: 1, memory_bytes: bytes} = Ets.collect()[ref]
    assert bytes > 0
  end

  test "allocator fragmentation needs a large and mostly unused reserve" do
    assert %{carriers_bytes: carriers, used_bytes: used} = Allocators.collect()
    assert carriers >= used and used > 0

    vm = Map.put(@vm, :allocators, %{carriers_bytes: 1024 * @mib, used_bytes: 200 * @mib})

    assert %{findings: [%{type: :allocator_fragmentation, evidence: %{unused_bytes: unused}}]} =
             Diagnostics.report(vm, %{}, nil, 10)

    assert unused == 824 * @mib
    half_used = Map.put(@vm, :allocators, %{carriers_bytes: 1024 * @mib, used_bytes: 600 * @mib})
    assert %{findings: []} = Diagnostics.report(half_used, %{}, nil, 10)
  end

  test "a process doing most of the sampled work at a high rate is busy" do
    other = spawn(fn -> :ok end)

    current = %{
      self() => %{@info | reductions: 30_000_000},
      other => %{@info | reductions: 1_000}
    }

    before = %{self() => %{@info | at: 750}, other => %{@info | at: 750}}

    assert %{
             findings: [%{type: :busy_process, evidence: evidence}],
             cpu: %{top_processes: [top | _]}
           } =
             Diagnostics.report(@vm, current, before, 10)

    assert evidence.reductions_per_second == 120_000_000
    assert top.pid == inspect(self())

    slow = %{current | self() => %{@info | reductions: 1_000_000}}
    assert %{findings: []} = Diagnostics.report(@vm, slow, before, 10)

    # Fast, but sharing the work evenly: no single process stands out.
    shared = %{current | other => %{@info | reductions: 30_000_000}}
    assert %{findings: []} = Diagnostics.report(@vm, shared, before, 10)
  end

  test "supervisor restarts outrank a process warning of the same severity" do
    s = %{
      pid: self(),
      name: nil,
      intensity: 4,
      period: 5,
      restarts: [100, 100],
      active_children: 1
    }

    current = %{self() => %{@info | message_queue_len: 900}}

    assert %{findings: [%{type: :supervisor_restarts}, %{type: :long_mailbox}]} =
             Diagnostics.report(@vm, current, nil, 10, Supervisors.findings([s], 100))
  end

  test "the tool reports what the new checks covered" do
    assert {:ok, json} = Tools.call("diagnose", %{"quick" => true})
    refute json =~ "secret-ets-value"
    report = Jason.decode!(json)
    assert report["coverage"]["supervisors"]["checked"] > 0
    assert report["coverage"]["ets_tables"] > 0
    assert report["vm"]["allocators"]["carriers_bytes"] > 0
  end
end
