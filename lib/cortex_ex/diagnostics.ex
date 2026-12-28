defmodule CortexEx.Diagnostics do
  @moduledoc false

  alias CortexEx.Diagnostics.{Allocators, Calls, Conclusions, Ets, Memory, Postgrex, Supervisors}

  alias CortexEx.Diagnostics.{Broadway, EMQX, Mnesia, RabbitMQ, VMConfig}

  @max_processes 10_000
  @supervisor_budget_ms 300
  @interval_ms 250
  # A process counts as busy when it does more than half of the sampled work
  # at this rate or more. Reductions are not CPU time; this is a heuristic.
  @busy_reductions_per_second 50_000_000
  @mib 1024 * 1024
  # A queue must grow by at least this many messages between samples to count as growth.
  @min_queue_growth 10
  # Findings about the whole node or a subsystem rank above single processes and tables.
  @vm_types [
    :cpu_throttling,
    :container_memory_pressure,
    :cgroup_oom_kill,
    :atom_table,
    :process_count,
    :port_count,
    :run_queue,
    :allocator_fragmentation,
    :supervisor_restarts,
    :rabbitmq_resource_alarm,
    :pool_queue
  ]
  @memory_step "Compare heap_growth and binary_leak for this PID before assuming a leak."
  @limits [
    {:atom_table, :atom_count, :atom_limit, "Check for unbounded atom creation from input."},
    {:process_count, :process_count, :process_limit,
     "Check supervision_tree for unexpected children."},
    {:port_count, :port_count, :port_limit, "Check for unclosed sockets or external programs."}
  ]

  @doc false
  def sample_processes(pids) do
    if length(pids) > @max_processes, do: Enum.take_random(pids, @max_processes), else: pids
  end

  def run(quick, limit), do: quick |> collect_report(limit) |> Conclusions.enrich()

  def collect_report(quick, limit) do
    memory = :erlang.memory() |> Map.new()
    pids = Process.list() |> List.delete(self())
    # Random sample so large nodes don't always skip the newest processes.
    sample = sample_processes(pids)

    # Walk the supervisors while the processes are being sampled.
    supervisors_task = supervisor_task()

    config_start = unless quick, do: VMConfig.snapshot()
    gc_start = unless quick, do: Memory.gc_snapshot()

    {before, ets_before, edges_before} =
      if quick do
        {nil, nil, nil}
      else
        initial = initial_processes(sample)
        ets = Ets.collect()
        edges = Calls.edges(initial)
        wait_interval()
        {initial, ets, edges}
      end

    config_end = VMConfig.snapshot()
    gc_pressure = if gc_start, do: Memory.gc_delta(gc_start, Memory.gc_snapshot())

    current = current_processes(sample)

    ets_now = Ets.collect()
    edges_now = Calls.edges(current)

    supervisors = await_supervisors(supervisors_task)

    vm = Map.put(vm_metrics(memory), :allocators, Allocators.collect())

    coverage = %{
      eligible: length(pids),
      sampled: map_size(current),
      truncated: length(pids) > @max_processes,
      supervisors: Map.take(supervisors, [:checked, :skipped, :unsupported, :complete]),
      ets_tables: map_size(ets_now)
    }

    config = VMConfig.report(config_start, config_end, vm)
    broker = RabbitMQ.snapshot()
    pipelines = Broadway.snapshot(broker)
    postgres = Postgrex.local()

    {handlers, handler_findings} = CortexEx.Diagnostics.TelemetryHandlers.diagnostics()
    emqx = EMQX.snapshot()
    mnesia = Mnesia.snapshot()
    ranch = CortexEx.Diagnostics.Ranch.snapshot()
    http = CortexEx.Diagnostics.HTTPServer.snapshot()

    extra =
      EMQX.findings(emqx) ++
        Mnesia.findings(mnesia) ++
        CortexEx.Diagnostics.Ranch.findings(ranch) ++
        CortexEx.Diagnostics.HTTPServer.findings(http) ++
        handler_findings ++
        VMConfig.findings(config) ++
        RabbitMQ.findings(broker) ++
        Broadway.findings(pipelines) ++
        Postgrex.findings(postgres.pools) ++
        Supervisors.findings(supervisors.supervisors) ++
        Ets.findings(ets_now, ets_before) ++
        Calls.findings(edges_now, edges_before, current)

    report(vm, current, before, limit, extra)
    |> Map.put(:emqx, emqx)
    |> Map.put(:mnesia, mnesia)
    |> Map.put(:ranch, ranch)
    |> Map.put(:bandit, http)
    |> Map.put(:telemetry_handlers, handlers)
    |> Map.put(:vm_config, config)
    |> Map.put(:memory, %{
      breakdown: Memory.breakdown(memory),
      native: Memory.native(memory.total),
      gc_pressure: gc_pressure
    })
    |> Map.put(:coverage, coverage)
    |> Map.put(:postgrex, postgres)
    |> Map.put(:rabbitmq, RabbitMQ.summary(broker))
    |> Map.put(:broadway, Broadway.summary(pipelines))
  end

  @doc false
  def wait_interval, do: Process.sleep(@interval_ms)

  @doc false
  def supervisor_task, do: Task.async(fn -> Supervisors.collect(@supervisor_budget_ms) end)

  @doc false
  def await_supervisors(task) do
    case Task.yield(task, @supervisor_budget_ms + 200) ||
           Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> %{supervisors: [], checked: 0, skipped: 0, unsupported: 0, complete: false}
    end
  end

  @doc false
  def initial_processes(sample),
    do: collect(sample, [:message_queue_len, :reductions, :current_function])

  @doc false
  def current_processes(sample) do
    collect(sample, [
      :message_queue_len,
      :reductions,
      :memory,
      :registered_name,
      :current_location
    ])
  end

  def vm_metrics(memory) do
    Map.merge(scheduler_metrics(), %{
      memory_bytes: Map.take(memory, [:total, :processes, :binary, :ets, :atom, :code, :system]),
      limits: resource_limits(:all)
    })
  end

  @doc false
  def resource_limits(selected) do
    for {name, count, max, _} <- @limits,
        selected == :all or name == selected,
        into: %{},
        do: {name, %{used: :erlang.system_info(count), limit: :erlang.system_info(max)}}
  end

  @doc false
  def scheduler_metrics do
    %{
      schedulers_online: :erlang.system_info(:schedulers_online),
      run_queue:
        normal_run_queue(:erlang.statistics(:run_queue_lengths), :erlang.system_info(:schedulers))
    }
  end

  # The dirty CPU queue follows all normal queues, including those of offline schedulers.
  @doc false
  def normal_run_queue(lengths, scheduler_count) do
    lengths |> Enum.take(scheduler_count) |> Enum.sum()
  end

  defp collect(pids, fields) do
    for pid <- pids, info = Process.info(pid, fields), into: %{} do
      {pid, Map.put(Map.new(info), :at, System.monotonic_time(:millisecond))}
    end
  end

  def report(vm, current, before, limit, extra \\ []) do
    work = if before, do: reductions(current, before), else: []

    scored =
      resource_findings(vm.limits) ++
        scheduler_findings(vm) ++
        allocator_findings(vm[:allocators]) ++
        process_findings(current, before) ++ busy_findings(current, work) ++ extra

    scored
    |> rank(limit)
    |> Map.merge(%{mode: if(before, do: :sampled, else: :quick), vm: vm})
    |> attach_cpu(current, before, work)
  end

  @doc false
  def resource_findings(limits) do
    for {name, _, _, action} <- @limits,
        %{used: used, limit: max} = usage <- [limits[name]],
        used * 100 >= max * 80 do
      # Score relative to the warning threshold, like run queue and process findings.
      finding(name, used * 100 >= max * 95, usage, action, used / (max * 0.8))
    end
  end

  @doc false
  def scheduler_findings(vm) do
    if vm.run_queue >= 2 * vm.schedulers_online do
      [
        finding(
          :run_queue,
          vm.run_queue >= 8 * vm.schedulers_online,
          Map.take(vm, [:run_queue, :schedulers_online]),
          "Repeat the sample to confirm sustained scheduler pressure.",
          vm.run_queue / (2 * vm.schedulers_online)
        )
      ]
    else
      []
    end
  end

  @doc false
  def allocator_findings(allocators) do
    case allocators do
      %{carriers_bytes: carriers, used_bytes: used}
      when carriers - used >= 256 * @mib and used * 2 < carriers ->
        [
          finding(
            :allocator_fragmentation,
            false,
            %{
              carriers_bytes: carriers,
              used_bytes: used,
              unused_bytes: carriers - used,
              usage: Float.round(used / carriers, 2)
            },
            "The allocators hold memory they are not using. Compare over repeated calls; " <>
              "long-lived binaries or ETS churn can keep carriers from being released.",
            (carriers - used) / (256 * @mib)
          )
        ]

      _ ->
        []
    end
  end

  @doc false
  def process_findings(current, before, scope \\ :all) do
    for {pid, info} <- current,
        info.message_queue_len >= 100 or (scope == :all and info.memory >= 100 * @mib) do
      process_finding(pid, info, before && before[pid])
    end
  end

  @doc false
  def busy_findings(current, work) do
    for w <- work,
        w.delta * 2 > w.total and w.reductions_per_second >= @busy_reductions_per_second do
      info = current[w.pid]

      finding(
        :busy_process,
        false,
        %{
          pid: inspect(w.pid),
          name: name(info),
          current_function: inspect(current_function(info)),
          reductions_per_second: w.reductions_per_second,
          reductions_share: w.share
        },
        "One process did most of the node's sampled work. Repeat the sample, then check its current function with process_info.",
        w.reductions_per_second / @busy_reductions_per_second
      )
    end
  end

  @doc false
  def rank(scored, limit) do
    findings =
      scored
      # Within a severity, VM-wide findings outrank single processes and tables.
      |> Enum.sort_by(
        fn {score, item} ->
          {item.severity == :critical, item.type in @vm_types, score}
        end,
        :desc
      )
      |> Enum.map(&elem(&1, 1))

    %{
      status:
        case findings do
          [] -> :ok
          [first | _] -> first.severity
        end,
      finding_count: length(findings),
      findings: Enum.take(findings, limit)
    }
  end

  @doc false
  def attach_cpu(report, current, before, work) do
    if before do
      top =
        for w <- Enum.take(work, 5) do
          %{
            pid: inspect(w.pid),
            name: name(current[w.pid]),
            reductions_per_second: w.reductions_per_second,
            reductions_share: w.share
          }
        end

      Map.put(report, :cpu, %{top_processes: top})
    else
      report
    end
  end

  # Reductions each process did between the samples, busiest first.
  @doc false
  def reductions(current, before) do
    deltas =
      for {pid, info} <- current,
          prev = before[pid],
          delta = info.reductions - prev.reductions,
          delta > 0 do
        {pid, delta, max(info.at - prev.at, 1)}
      end

    total = deltas |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    deltas
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.map(fn {pid, delta, elapsed} ->
      %{
        pid: pid,
        delta: delta,
        total: total,
        reductions_per_second: div(delta * 1000, elapsed),
        share: Float.round(delta / total, 2)
      }
    end)
  end

  defp name(%{registered_name: name}) when is_atom(name) and name != [], do: inspect(name)
  defp name(_), do: nil

  defp process_finding(pid, info, previous) do
    queue = info.message_queue_len
    memory = info.memory

    evidence = %{
      pid: inspect(pid),
      name: name(info),
      current_function: inspect(current_function(info)),
      memory_bytes: memory,
      message_queue_len: queue
    }

    evidence =
      case info do
        %{current_location: {_, _, _, metadata}} ->
          case {metadata[:file], metadata[:line]} do
            {file, line} when is_list(file) and is_integer(line) ->
              Map.put(evidence, :location, %{file: Path.basename(to_string(file)), line: line})

            _ ->
              evidence
          end

        _ ->
          evidence
      end

    evidence =
      if previous do
        elapsed = max(info.at - previous.at, 1)
        delta = queue - previous.message_queue_len

        Map.merge(evidence, %{
          interval_ms: elapsed,
          queue_delta: delta,
          growth_per_second: Float.round(delta * 1000 / elapsed, 1),
          reductions_delta: info.reductions - previous.reductions
        })
      else
        evidence
      end

    {type, action} =
      cond do
        queue >= 100 and Map.get(evidence, :queue_delta, 0) >= @min_queue_growth ->
          {:mailbox_growth,
           "Queue grew during sampling. Check producers and slow callbacks with process_info."}

        queue >= 100 ->
          {:long_mailbox,
           "Check process_info for blocked work and repeat to see if the queue drains."}

        true ->
          {:large_process, @memory_step}
      end

    action =
      if type != :large_process and memory >= 100 * @mib,
        do: "#{action} Memory is also high: #{@memory_step}",
        else: action

    finding(
      type,
      queue >= 1000 or memory >= 500 * @mib,
      evidence,
      action,
      max(queue / 100, memory / (100 * @mib))
    )
  end

  @doc false
  def current_function(%{current_location: {mod, fun, arity, _}}), do: {mod, fun, arity}
  def current_function(info), do: info[:current_function]

  @doc false
  def finding(type, critical, evidence, action, score) do
    {score,
     %{
       type: type,
       severity: if(critical, do: :critical, else: :warning),
       evidence: evidence,
       next_step: action
     }}
  end
end
