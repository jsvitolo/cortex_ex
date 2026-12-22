defmodule CortexEx.Diagnostics.VMConfig do
  @moduledoc false
  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.Cgroups

  def snapshot do
    Map.put(Cgroups.snapshot(), :at, System.monotonic_time(:millisecond))
  end

  def inspect_vm do
    first = snapshot()

    last =
      if first.cpu || first.memory do
        Process.sleep(250)
        snapshot()
      else
        first
      end

    vm = Diagnostics.vm_metrics(%{})
    report = report(first, last, vm)
    Map.put(report, :findings, Enum.map(findings(report), &elem(&1, 1)))
  end

  def report(first, last, vm) do
    available = :erlang.system_info(:logical_processors_available)
    schedulers = vm.schedulers_online
    first = if first && first.at < last.at, do: first
    cpu = cpu(last.cpu, first && first.cpu)
    memory = memory(last.memory, first && first.memory)
    quota = cpu && cpu.quota_cores

    capacity =
      [quota, available] |> Enum.filter(&(is_number(&1) and &1 > 0)) |> Enum.min(fn -> nil end)

    %{
      status: last.status,
      window_ms: if(first, do: last.at - first.at),
      schedulers_online: schedulers,
      schedulers: :erlang.system_info(:schedulers),
      dirty_cpu_online: :erlang.system_info(:dirty_cpu_schedulers_online),
      dirty_io: :erlang.system_info(:dirty_io_schedulers),
      logical_processors_available: if(is_integer(available), do: available),
      cpu_capacity: capacity,
      excess_schedulers: if(capacity, do: max(schedulers - ceil(capacity), 0)),
      busy_wait: busy_wait(:erlang.system_info(:emu_args)),
      limits: vm.limits,
      cpu: cpu,
      memory: memory
    }
  end

  # Report explicit emulator flags only. Do not return argv or enable
  # microstate accounting to measure time spent spinning.
  @doc false
  def busy_wait(argv) do
    flags = %{~c"-sbwt" => :normal, ~c"-sbwtdcpu" => :dirty_cpu, ~c"-sbwtdio" => :dirty_io}
    defaults = %{normal: :default, dirty_cpu: :default, dirty_io: :default}

    argv
    |> Enum.take_while(&(&1 != ~c"--"))
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(defaults, fn [flag, value], acc ->
      if Map.has_key?(flags, flag) and
           value in [~c"none", ~c"very_short", ~c"short", ~c"medium", ~c"long", ~c"very_long"] do
        Map.put(acc, flags[flag], List.to_string(value))
      else
        acc
      end
    end)
  end

  defp cpu(nil, _), do: nil

  defp cpu(now, before) do
    periods = delta(before, now, :periods)
    throttled = delta(before, now, :throttled_periods)
    time = delta(before, now, :throttled_us)

    window =
      if is_integer(periods) and is_integer(throttled) and throttled <= periods and
           (is_integer(time) or is_nil(now.throttled_us) or is_nil(before.throttled_us)) do
        %{
          periods: periods,
          throttled_periods: throttled,
          throttled_us: time,
          throttled_periods_pct: if(periods > 0, do: Float.round(100 * throttled / periods, 2))
        }
      end

    now |> Map.delete(:scope) |> Map.put(:window, window)
  end

  defp memory(nil, _), do: nil

  defp memory(now, before) do
    pct =
      if now.used_bytes && now.limit_bytes,
        do: Float.round(100 * now.used_bytes / now.limit_bytes, 2)

    now
    |> Map.delete(:scope)
    |> Map.merge(%{used_pct: pct, oom_kills_delta: delta(before, now, :oom_kills)})
  end

  defp delta(%{scope: scope} = first, %{scope: scope} = last, key) do
    if is_integer(last[key]) and is_integer(first[key]) and last[key] >= first[key],
      do: last[key] - first[key]
  end

  defp delta(_, _, _), do: nil

  def findings(report) do
    pct = report.memory && report.memory.used_pct
    kills = report.memory && report.memory.oom_kills_delta
    window = report.cpu && report.cpu.window

    memory =
      if is_number(pct) and report.memory.used_bytes * 100 >= report.memory.limit_bytes * 85 do
        [
          Diagnostics.finding(
            :container_memory_pressure,
            report.memory.used_bytes * 100 >= report.memory.limit_bytes * 95,
            report.memory,
            "Compare cgroup usage with memory_breakdown and RSS. Check sibling workloads and reclaimable cache before attributing pressure to the BEAM.",
            pct / 85
          )
        ]
      else
        []
      end

    oom =
      if is_integer(kills) and kills > 0 do
        [
          Diagnostics.finding(
            :cgroup_oom_kill,
            true,
            report.memory,
            "Inspect container termination events and the cgroup memory limit. The killed process may belong to another workload.",
            kills + 1
          )
        ]
      else
        []
      end

    cpu =
      if window && window.periods >= 2 && window.throttled_periods * 100 >= window.periods * 20 do
        evidence =
          Map.take(report, [
            :cpu,
            :window_ms,
            :schedulers_online,
            :cpu_capacity,
            :excess_schedulers,
            :busy_wait
          ])

        [
          Diagnostics.finding(
            :cpu_throttling,
            window.throttled_periods * 2 >= window.periods,
            evidence,
            "Compare the CPU quota with online schedulers and check sustained throttling in history before tuning scheduler or busy-wait options.",
            window.throttled_periods_pct / 20
          )
        ]
      else
        []
      end

    oom ++ memory ++ cpu
  end
end
