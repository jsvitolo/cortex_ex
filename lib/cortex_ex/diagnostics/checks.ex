defmodule CortexEx.Diagnostics.Checks do
  @moduledoc false
  alias CortexEx.Diagnostics

  alias CortexEx.Diagnostics.{
    Allocators,
    Broadway,
    Calls,
    Cluster,
    Conclusions,
    EMQX,
    Ets,
    HTTPServer,
    Memory,
    Mnesia,
    Postgrex,
    RabbitMQ,
    Ranch,
    Supervisors,
    TelemetryHandlers,
    VMConfig
  }

  @sampled ~w(queues calls processes memory ets vm_config)
  @single ~w(supervisors schedulers atoms ports logs distribution postgrex rabbitmq broadway bandit cowboy ranch mnesia emqx telemetry_handlers)

  def names, do: @sampled ++ @single

  def run(check, quick, limit) do
    sampled = not quick and check in @sampled
    {details, scored} = collect(check, sampled)
    report = Diagnostics.rank(scored, limit)

    report =
      if report.status == :ok and
           details[:status] in [:unavailable, :disabled, :unsupported, :partial],
         do: %{report | status: details.status},
         else: report

    Map.merge(report, %{
      check: check,
      mode: if(sampled, do: :sampled, else: :quick),
      details: details
    })
  end

  defp collect(check, sampled) when check in ~w(queues calls processes) do
    pids = Process.list() |> List.delete(self())
    sample = Diagnostics.sample_processes(pids)
    before = if sampled, do: Diagnostics.initial_processes(sample)
    edges = if sampled and check == "calls", do: Calls.edges(before)
    if sampled, do: Diagnostics.wait_interval()
    current = Diagnostics.current_processes(sample)

    coverage = %{
      eligible: length(pids),
      sampled: map_size(current),
      truncated: length(pids) > length(sample)
    }

    {details, findings} =
      case check do
        "calls" ->
          links = Calls.edges(current)
          {%{waiting: map_size(links)}, Calls.findings(links, edges, current)}

        "queues" ->
          max_queue =
            current |> Map.values() |> Enum.map(& &1.message_queue_len) |> Enum.max(fn -> 0 end)

          {%{max_mailbox: max_queue}, Diagnostics.process_findings(current, before, :queues)}

        "processes" ->
          limits = Diagnostics.resource_limits(:process_count)
          work = if before, do: Diagnostics.reductions(current, before), else: []
          details = Diagnostics.attach_cpu(%{limits: limits}, current, before, work)

          {details,
           Diagnostics.resource_findings(limits) ++
             Diagnostics.process_findings(current, before) ++
             Diagnostics.busy_findings(current, work)}
      end

    {Map.put(details, :coverage, coverage), findings}
  end

  defp collect("ets", sampled) do
    before = initial(sampled, &Ets.collect/0)
    tables = Ets.collect()
    {%{ets_tables: map_size(tables)}, Ets.findings(tables, before)}
  end

  defp collect("supervisors", _) do
    data = Diagnostics.supervisor_task() |> Diagnostics.await_supervisors()
    {Map.delete(data, :supervisors), Supervisors.findings(data.supervisors)}
  end

  defp collect("memory", sampled) do
    memory = Map.new(:erlang.memory())
    before = initial(sampled, &Memory.gc_snapshot/0)
    gc = if sampled, do: Memory.gc_delta(before, Memory.gc_snapshot())
    allocators = Allocators.collect()

    {%{
       breakdown: Memory.breakdown(memory),
       native: Memory.native(memory.total),
       gc_pressure: gc,
       allocators: allocators
     }, Diagnostics.allocator_findings(allocators)}
  end

  defp collect("vm_config", sampled) do
    before = initial(sampled, &VMConfig.snapshot/0)
    data = VMConfig.report(before, VMConfig.snapshot(), Diagnostics.vm_metrics(%{}))
    {data, VMConfig.findings(data)}
  end

  defp collect("schedulers", _) do
    metrics = Diagnostics.scheduler_metrics()
    {metrics, Diagnostics.scheduler_findings(metrics)}
  end

  defp collect(check, _) when check in ["ports", "atoms"] do
    limits = Diagnostics.resource_limits(if(check == "ports", do: :port_count, else: :atom_table))
    {%{limits: limits}, Diagnostics.resource_findings(limits)}
  end

  defp collect("logs", _), do: {Conclusions.recent_logs(), []}

  defp collect("distribution", _) do
    peers = CortexEx.Cluster.names() -- [Atom.to_string(node())]
    links = Cluster.links(Enum.take(peers, 8))
    {%{alive: Node.alive?(), links: links, omitted_nodes: length(peers) - map_size(links)}, []}
  end

  defp collect("emqx", _) do
    data = EMQX.snapshot()
    {data, EMQX.findings(data)}
  end

  defp collect("rabbitmq", _) do
    data = RabbitMQ.snapshot()
    {RabbitMQ.summary(data), RabbitMQ.findings(data)}
  end

  defp collect("broadway", _) do
    data = Broadway.snapshot(RabbitMQ.snapshot())
    {Broadway.summary(data), Broadway.findings(data)}
  end

  defp collect("postgrex", _) do
    data = Postgrex.local()
    {data, Postgrex.findings(data.pools)}
  end

  defp collect(name, _) when name in ["cowboy", "ranch"] do
    data = Ranch.snapshot(if(name == "cowboy", do: :cowboy, else: :ranch))
    {data, Ranch.findings(data)}
  end

  defp collect("mnesia", _) do
    data = Mnesia.snapshot()
    {data, Mnesia.findings(data)}
  end

  defp collect("bandit", _) do
    data = HTTPServer.snapshot()
    {data, HTTPServer.findings(data)}
  end

  defp collect("telemetry_handlers", _), do: TelemetryHandlers.diagnostics()

  defp initial(false, _), do: nil

  defp initial(true, fun) do
    value = fun.()
    Diagnostics.wait_interval()
    value
  end
end
