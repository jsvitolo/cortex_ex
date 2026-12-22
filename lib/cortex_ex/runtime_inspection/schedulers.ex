defmodule CortexEx.RuntimeInspection.Schedulers do
  @moduledoc false
  @compile {:no_warn_undefined, :trace}
  @types [:scheduler, :dirty_cpu_scheduler, :dirty_io_scheduler, :poll]
  @limit 100

  # The inspection worker can be killed on timeout or heap exhaustion. Keep the
  # VM flag in a separate process whose only inputs are bounded VM snapshots.
  def measure(duration, caller) do
    worker = self()

    {owner, ref} =
      spawn_monitor(fn ->
        worker_ref = Process.monitor(worker)
        caller_ref = Process.monitor(caller)
        previous = :erlang.system_flag(:microstate_accounting, true)

        result =
          try do
            start = now()
            first = snapshot()

            receive do
              {:DOWN, monitor, :process, _, _} when monitor in [worker_ref, caller_ref] ->
                {:error, "Scheduler inspection cancelled"}
            after
              duration ->
                last = snapshot()
                {first, last, now() - start, previous}
            end
          after
            unless previous, do: :erlang.system_flag(:microstate_accounting, false)
          end

        send(worker, {self(), result})
      end)

    receive do
      {^owner, result} ->
        Process.demonitor(ref, [:flush])

        case result do
          {first, last, elapsed, previous} -> summarize(first, last, elapsed, previous)
          error -> error
        end

      {:DOWN, ^ref, :process, _, _} ->
        {:error, "Microstate accounting unavailable"}
    end
  end

  defp snapshot do
    for %{type: type, id: id, counters: counters} <- :erlang.statistics(:microstate_accounting),
        type in @types,
        into: %{} do
      {{type, id},
       Map.new(counters, fn
         {key, {ticks, _count}} -> {key, ticks}
         entry -> entry
       end)}
    end
  end

  def summarize(first, last, elapsed, previous) do
    threads =
      for {id, counters} <- last,
          before = first[id],
          Map.keys(before) |> Enum.sort() == Enum.sort(Map.keys(counters)) do
        {id, Map.new(counters, fn {state, value} -> {state, value - before[state]} end)}
      end

    if threads == [] or length(threads) != map_size(first) or length(threads) != map_size(last) or
         Enum.any?(threads, fn {_, counters} -> Enum.any?(counters, fn {_, n} -> n < 0 end) end) do
      {:error, "Microstate counters unavailable, changed or reset during sampling"}
    else
      pools =
        threads
        |> Enum.group_by(fn {{type, _}, _} -> type end, &elem(&1, 1))
        |> Map.new(&pool/1)

      {:ok, %{elapsed_ms: elapsed, accounting_already_enabled: previous, pools: pools}}
    end
  end

  defp pool({type, rows}) do
    totals =
      Enum.reduce(rows, fn row, acc -> Map.merge(row, acc, fn _, a, b -> a + b end) end)

    total = Enum.sum(Map.values(totals))

    states =
      Map.new(totals, fn {state, ticks} ->
        {state,
         %{
           time_us: :erlang.convert_time_unit(ticks, :perf_counter, :microsecond),
           percent: if(total > 0, do: Float.round(100 * ticks / total, 2))
         }}
      end)

    {type,
     %{
       threads: length(rows),
       states: states,
       unavailable: [:busy_wait, :nif] -- Map.keys(states)
     }}
  end

  def watch(duration, threshold, caller) do
    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :system, 3) do
      ref = Process.monitor(caller)
      session = :trace.session_create(:cortex_long_schedules, self(), [])

      try do
        :ok = :trace.system(session, :long_schedule, threshold)
        start = now()
        events = collect(ref, start + duration, @limit, [])

        {:ok,
         %{
           elapsed_ms: now() - start,
           threshold_ms: threshold,
           count: length(events),
           limit_reached: length(events) == @limit,
           events: Enum.sort_by(events, & &1.duration_ms, :desc)
         }}
      after
        :trace.session_destroy(session)
        Process.demonitor(ref, [:flush])
      end
    else
      {:error, "Isolated long schedule monitoring requires OTP 28 or later"}
    end
  end

  defp collect(_, _, 0, events), do: events

  defp collect(ref, deadline, left, events) do
    remaining = deadline - now()

    if remaining > 0 do
      receive do
        {:DOWN, ^ref, :process, _, _} ->
          events

        {:monitor, target, :long_schedule, info} when is_pid(target) or is_port(target) ->
          collect(ref, deadline, left - 1, [event(target, info) | events])
      after
        remaining -> events
      end
    else
      events
    end
  end

  def event(pid, info) when is_pid(pid) do
    %{
      pid: inspect(pid),
      duration_ms: info[:timeout],
      entered: location(info[:in]),
      exited: location(info[:out])
    }
  end

  def event(port, info) when is_port(port) do
    %{port: inspect(port), duration_ms: info[:timeout], operation: info[:port_op]}
  end

  defp location({m, f, a}) when is_atom(m) and is_atom(f) and is_integer(a),
    do: Exception.format_mfa(m, f, a)

  defp location(_), do: nil
  defp now, do: System.monotonic_time(:millisecond)
end
