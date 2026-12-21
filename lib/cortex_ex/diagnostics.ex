defmodule CortexEx.Diagnostics do
  @moduledoc false

  @max_processes 10_000
  @mib 1024 * 1024
  @limits [
    {:atom_table, :atom_count, :atom_limit, "Check for unbounded atom creation from input."},
    {:process_count, :process_count, :process_limit,
     "Check supervision_tree for unexpected children."},
    {:port_count, :port_count, :port_limit, "Check for unclosed sockets or external programs."}
  ]

  def run(quick, limit) do
    memory = :erlang.memory() |> Map.new()
    pids = Process.list() |> List.delete(self())
    sample = Enum.take(pids, @max_processes)

    before =
      unless quick do
        initial = collect(sample, [:message_queue_len, :reductions])
        Process.sleep(250)
        initial
      end

    current =
      collect(sample, [
        :message_queue_len,
        :reductions,
        :memory,
        :registered_name,
        :current_function
      ])

    vm = %{
      memory_bytes: Map.take(memory, [:total, :processes, :binary, :ets, :atom, :code, :system]),
      schedulers_online: :erlang.system_info(:schedulers_online),
      run_queue: :erlang.statistics(:run_queue),
      limits:
        Map.new(@limits, fn {name, count, max, _} ->
          {name, %{used: :erlang.system_info(count), limit: :erlang.system_info(max)}}
        end)
    }

    coverage = %{
      eligible: length(pids),
      sampled: map_size(current),
      truncated: length(pids) > @max_processes
    }

    report(vm, current, before, limit) |> Map.put(:coverage, coverage)
  end

  defp collect(pids, fields) do
    for pid <- pids, info = Process.info(pid, fields), into: %{} do
      {pid, Map.put(Map.new(info), :at, System.monotonic_time(:millisecond))}
    end
  end

  def report(vm, current, before, limit) do
    resources =
      for {name, _, _, action} <- @limits,
          %{used: used, limit: max} = usage = Map.fetch!(vm.limits, name),
          used * 100 >= max * 80 do
        finding(name, used * 100 >= max * 95, usage, action, used / max)
      end

    schedulers =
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

    processes =
      for {pid, info} <- current,
          info.message_queue_len >= 100 or info.memory >= 100 * @mib do
        process_finding(pid, info, before && before[pid])
      end

    findings =
      (resources ++ schedulers ++ processes)
      |> Enum.sort_by(fn {score, item} -> {item.severity == :critical, score} end, :desc)
      |> Enum.map(&elem(&1, 1))

    %{
      status:
        case findings do
          [] -> :ok
          [first | _] -> first.severity
        end,
      mode: if(before, do: :sampled, else: :quick),
      vm: vm,
      finding_count: length(findings),
      findings: Enum.take(findings, limit)
    }
  end

  defp process_finding(pid, info, previous) do
    queue = info.message_queue_len
    memory = info.memory

    evidence = %{
      pid: inspect(pid),
      name: if(info.registered_name != [], do: inspect(info.registered_name)),
      current_function: inspect(info.current_function),
      memory_bytes: memory,
      message_queue_len: queue
    }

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
        queue >= 100 and Map.get(evidence, :queue_delta, 0) > 0 ->
          {:mailbox_growth,
           "Queue grew during sampling. Check producers and slow callbacks with process_info."}

        queue >= 100 ->
          {:long_mailbox,
           "Check process_info for blocked work and repeat to see if the queue drains."}

        true ->
          {:large_process, "Compare memory with process_info over time before assuming a leak."}
      end

    finding(
      type,
      queue >= 1000 or memory >= 500 * @mib,
      evidence,
      action,
      max(queue / 100, memory / (100 * @mib))
    )
  end

  defp finding(type, critical, evidence, action, score) do
    {score,
     %{
       type: type,
       severity: if(critical, do: :critical, else: :warning),
       evidence: evidence,
       next_step: action
     }}
  end
end
