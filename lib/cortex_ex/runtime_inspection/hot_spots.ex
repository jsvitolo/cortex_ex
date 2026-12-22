defmodule CortexEx.RuntimeInspection.HotSpots do
  @moduledoc false
  alias CortexEx.Diagnostics

  @max_candidates 1500
  @max_depth 8
  @max_stacks 256
  @runtime_apps [:kernel, :stdlib, :elixir, :logger, :compiler, :erts, :cortex_ex]
  @compile {:no_warn_undefined,
            [{:erlang, :processes_iterator, 0}, {:erlang, :processes_next, 1}]}

  def measure(duration, limit, interval) do
    start = now()
    deadline = start + duration
    population = :erlang.system_info(:process_count)

    case candidates(population) do
      [] ->
        {:error, "Cannot safely enumerate processes on this runtime"}

      candidates ->
        measure_candidates(candidates, population, start, deadline, duration, limit, interval)
    end
  end

  defp measure_candidates(candidates, population, start, deadline, duration, limit, interval) do
    before = counters(candidates, deadline)
    Process.sleep(max(0, min(50, div(duration, 4)) - (now() - start)))
    current = counters(Map.keys(before), deadline)
    selected = Diagnostics.reductions(current, before) |> Enum.take(limit)
    scan_ms = now() - start

    if scan_ms >= duration do
      {:error, "Discovery exhausted the sampling window. Increase duration_ms."}
    else
      initial = %{stacks: %{}, statuses: %{}, dropped: 0, rounds: 0, missed: 0, active: %{}}
      state = sample(Enum.map(selected, & &1.pid), start + scan_ms, deadline, interval, initial)
      elapsed = now() - start
      report = summarize(state, limit, interval)

      processes =
        for item <- selected do
          %{
            pid: inspect(item.pid),
            reductions_delta: item.delta,
            active_samples: Map.get(state.active, item.pid, 0)
          }
        end

      coverage = %{
        population: population,
        compared: map_size(current),
        selected: length(selected),
        truncated: population - 1 > length(candidates),
        rounds: state.rounds,
        missed_slots: state.missed,
        dropped_stacks: state.dropped
      }

      result =
        Map.merge(report, %{
          coverage: coverage,
          processes: processes,
          elapsed_ms: elapsed,
          discovery_ms: scan_ms,
          interval_ms: interval,
          max_depth: @max_depth
        })

      CortexEx.Recorder.note_hot_spots(report.statuses)
      {:ok, result}
    end
  end

  # Avoid materializing a very large PID list in the heap-limited worker.
  defp candidates(population) do
    cond do
      population <= 10_000 ->
        pids = List.delete(Process.list(), self())
        if length(pids) > @max_candidates, do: Enum.take_random(pids, @max_candidates), else: pids

      function_exported?(:erlang, :processes_iterator, 0) ->
        Stream.unfold(:erlang.processes_iterator(), fn iter ->
          case :erlang.processes_next(iter) do
            :none -> nil
            pair -> pair
          end
        end)
        |> Stream.reject(&(&1 == self()))
        |> Stream.take(10_000)
        |> Enum.take_random(@max_candidates)

      population <= 50_000 ->
        Process.list() |> List.delete(self()) |> Enum.take_random(@max_candidates)

      true ->
        []
    end
  end

  defp counters(pids, deadline) do
    Enum.reduce_while(pids, %{}, fn pid, acc ->
      if now() >= deadline do
        {:halt, acc}
      else
        case Process.info(pid, :reductions) do
          {:reductions, n} -> {:cont, Map.put(acc, pid, %{reductions: n, at: now()})}
          nil -> {:cont, acc}
        end
      end
    end)
  end

  defp sample([], _, _, _, state), do: state
  defp sample(_, next, deadline, _, state) when next >= deadline, do: state

  defp sample(pids, next, deadline, interval, state) do
    Process.sleep(max(0, next - now()))
    # Advance against a fixed clock. Never replay missed ticks in a burst.
    current = now()
    skipped = div(max(0, min(current, deadline - 1) - next), interval)
    state = %{state | missed: state.missed + skipped * length(pids)}

    state =
      Enum.reduce(pids, state, fn pid, acc ->
        if now() < deadline do
          observe(acc, pid, Process.info(pid, [:status, :current_stacktrace]))
        else
          %{acc | missed: acc.missed + 1}
        end
      end)

    sample(pids, next + (skipped + 1) * interval, deadline, interval, %{
      state
      | rounds: state.rounds + 1
    })
  end

  defp observe(state, _, nil), do: count(state, :exited)

  defp observe(state, pid, info) do
    case info[:status] do
      status when status in [:running, :runnable] ->
        frames =
          for {m, f, a, _} when is_integer(a) <- Enum.take(info[:current_stacktrace], @max_depth),
              do: {m, f, a}

        state = count(state, :active)
        state = %{state | active: Map.update(state.active, pid, 1, &(&1 + 1))}

        if frames != [] and
             (map_size(state.stacks) < @max_stacks or Map.has_key?(state.stacks, frames)) do
          %{state | stacks: Map.update(state.stacks, frames, 1, &(&1 + 1))}
        else
          %{state | dropped: state.dropped + 1}
        end

      :garbage_collecting ->
        count(state, :gc)

      :waiting ->
        count(state, :waiting)

      _ ->
        count(state, :other)
    end
  end

  defp count(state, status),
    do: %{state | statuses: Map.update(state.statuses, status, 1, &(&1 + 1))}

  @doc false
  def summarize(state, limit, interval) do
    statuses = Map.merge(%{active: 0, waiting: 0, gc: 0, exited: 0, other: 0}, state.statuses)

    functions =
      Enum.reduce(state.stacks, %{}, fn {[leaf | _] = stack, n}, acc ->
        # Recursive frames count only once per sample towards inclusive time.
        Enum.reduce(Enum.uniq(stack), acc, fn frame, counts ->
          {own, inclusive} = Map.get(counts, frame, {0, 0})
          Map.put(counts, frame, {own + if(frame == leaf, do: n, else: 0), inclusive + n})
        end)
      end)

    ranking = fn index ->
      functions
      |> Enum.filter(fn {_, pair} -> elem(pair, index) > 0 end)
      |> Enum.sort_by(fn {frame, pair} -> {-elem(pair, index), frame} end)
      |> Enum.take(limit)
      |> Enum.map(fn {frame, {own, inclusive}} ->
        %{
          function: format(frame),
          own_samples: own,
          inclusive_samples: inclusive,
          estimated_own_ms: own * interval,
          estimated_inclusive_ms: inclusive * interval
        }
      end)
    end

    apps = Application.get_env(:cortex_ex, :hot_spot_apps, [])

    stacks =
      state.stacks
      |> Enum.sort_by(fn {stack, n} -> {-n, stack} end)
      |> Enum.take(limit)
      |> Enum.map(fn {stack, n} ->
        app =
          Enum.find(stack, fn {mod, _, _} ->
            owner = Application.get_application(mod)
            if apps == [], do: owner not in @runtime_apps, else: owner in apps
          end)

        %{
          frames: Enum.map(stack, &format/1),
          samples: n,
          first_application_frame: app && format(app)
        }
      end)

    %{statuses: statuses, top_own: ranking.(0), top_inclusive: ranking.(1), top_stacks: stacks}
  end

  defp format({mod, fun, arity}), do: Exception.format_mfa(mod, fun, arity)
  defp now, do: System.monotonic_time(:millisecond)
end
