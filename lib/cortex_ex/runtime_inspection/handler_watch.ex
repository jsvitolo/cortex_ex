defmodule CortexEx.RuntimeInspection.HandlerWatch do
  @moduledoc false
  alias CortexEx.Diagnostics.TelemetryHandlers, as: Handlers
  @compile {:no_warn_undefined, :telemetry}

  @interval 20
  @max_pids 256
  @max_functions 50

  def run(event, duration) do
    with {:ok, all} <- Handlers.inventory(),
         :ok <- check_version(),
         [_ | _] = rows <- Handlers.select(all, event),
         true <- :erlang.system_info(:process_count) <= 50_000 do
      functions = rows |> Enum.take(@max_functions) |> MapSet.new(& &1.mfa)
      shared = for row <- all, row.event != event, into: MapSet.new(), do: row.mfa
      counters = :atomics.new(3, [])

      with {:ok, state} <- observe(event, counters, duration, functions),
           {:ok, current} <- Handlers.inventory() do
        after_rows = Handlers.select(current, event)
        remaining = Map.new(after_rows, &{group_key(&1), &1.registrations})

        removed =
          for row <- rows,
              count = row.registrations - Map.get(remaining, group_key(row), 0),
              count > 0,
              do: Handlers.describe(%{row | registrations: count})

        samples =
          for {mfa, n} <- state.hits do
            {m, f, a} = mfa

            %{
              function: Exception.format_mfa(m, f, a),
              samples: n,
              shared_across_events: MapSet.member?(shared, mfa),
              longest_streak_ms: Map.get(state.longest, mfa, 0)
            }
          end

        failures = %{
          error: :atomics.get(counters, 1),
          exit: :atomics.get(counters, 2),
          throw: :atomics.get(counters, 3)
        }

        CortexEx.Recorder.note_handler_watch(failures)

        {:ok,
         %{
           event: Enum.map(event, &Atom.to_string/1),
           before: Handlers.summary(rows),
           after: Handlers.summary(after_rows),
           failures: failures,
           removed: Enum.take(removed, @max_functions),
           omitted_removals: max(length(removed) - @max_functions, 0),
           activity: Enum.sort_by(samples, & &1.samples, :desc),
           coverage: %{
             rounds: state.rounds,
             interval_ms: @interval,
             pid_limit: @max_pids,
             truncated: state.truncated,
             elapsed_ms: state.elapsed,
             functions: MapSet.size(functions),
             omitted_groups: max(length(rows) - @max_functions, 0)
           },
           interpretation:
             "Stack hits include waiting and other events using the same callback. Consecutive hits indicate possible slow handlers, not exact invocation durations. Removals may also be manual."
         }}
      end
    else
      :unsupported -> {:error, "Failure observation requires Telemetry 1.1 or newer"}
      [] -> {:error, "No handlers registered for that event"}
      false -> {:error, "Handler sampling supports nodes with up to 50000 processes"}
      {:error, reason} -> {:error, "Telemetry inventory: #{reason}"}
    end
  end

  defp group_key(row), do: {row.mfa, row.status == :local}

  defp check_version do
    case Application.spec(:telemetry, :vsn) do
      nil -> :unsupported
      vsn -> if Version.match?(to_string(vsn), ">= 1.1.0"), do: :ok, else: :unsupported
    end
  end

  # Runs in the emitter. Count only the failure class. Never forward the
  # handler ID, exception, stack, config or event payload to another process.
  def failure(_, _, %{event_name: event, kind: kind}, {event, counters})
      when kind in [:error, :exit, :throw] do
    index =
      case kind do
        :error -> 1
        :exit -> 2
        :throw -> 3
      end

    :atomics.add(counters, index, 1)
    :ok
  end

  def failure(_, _, _, _), do: :ok

  # A separate owner survives even a heap-limit kill of the inspection worker.
  # Wait for it to detach before returning or taking the final inventory.
  defp observe(event, counters, duration, functions) do
    worker = self()
    id = {__MODULE__, make_ref()}

    {owner, mon} =
      spawn_monitor(fn ->
        ref = Process.monitor(worker)

        try do
          :ok =
            :telemetry.attach(
              id,
              [:telemetry, :handler, :failure],
              &__MODULE__.failure/4,
              {event, counters}
            )

          send(worker, {id, :ready})

          receive do
            {^id, :stop} -> :ok
            {:DOWN, ^ref, :process, ^worker, _} -> :ok
          after
            duration + 500 -> :ok
          end
        after
          :telemetry.detach(id)
        end
      end)

    receive do
      {^id, :ready} ->
        state =
          try do
            start = now()

            sample(functions, start, start + duration, %{
              rounds: 0,
              selected: [],
              hits: %{},
              streaks: %{},
              longest: %{},
              truncated: false
            })
          after
            send(owner, {id, :stop})
          end

        receive do
          {:DOWN, ^mon, :process, ^owner, :normal} -> {:ok, state}
          {:DOWN, ^mon, :process, ^owner, _} -> {:error, "Failed to detach Telemetry observer"}
        after
          300 -> {:error, "Telemetry observer cleanup timed out"}
        end

      {:DOWN, ^mon, :process, ^owner, _} ->
        {:error, "Could not attach Telemetry observer"}
    after
      300 -> {:error, "Telemetry observer startup timed out"}
    end
  end

  defp sample(functions, start, deadline, state) do
    tick = now()

    if tick >= deadline do
      Map.put(state, :elapsed, tick - start)
    else
      # Hold the cohort across several ticks so a slow callback can be seen
      # more than once even when there are many more PIDs than sample slots.
      {selected, truncated} =
        if rem(state.rounds, 5) == 0 do
          pids = List.delete(Process.list(), self())

          if length(pids) > @max_pids,
            do: {Enum.take_random(pids, @max_pids), true},
            else: {pids, false}
        else
          {state.selected, state.truncated}
        end

      {hits, streaks, longest} =
        Enum.reduce_while(selected, {state.hits, %{}, state.longest}, fn pid, acc ->
          {hits, streaks, longest} = acc

          cond do
            now() >= deadline ->
              {:halt, acc}

            mfa = callback(pid, functions) ->
              key = {pid, mfa}
              since = Map.get(state.streaks, key, tick)

              {:cont,
               {Map.update(hits, mfa, 1, &(&1 + 1)), Map.put(streaks, key, since),
                Map.update(longest, mfa, tick - since, &max(&1, tick - since))}}

            true ->
              {:cont, acc}
          end
        end)

      Process.sleep(max(0, min(tick + @interval, deadline) - now()))

      sample(functions, start, deadline, %{
        state
        | hits: hits,
          streaks: streaks,
          longest: longest,
          selected: selected,
          truncated: state.truncated or truncated,
          rounds: state.rounds + 1
      })
    end
  end

  defp callback(pid, functions) do
    with {:current_stacktrace, stack} <- Process.info(pid, :current_stacktrace),
         {frames, [_ | _]} <-
           Enum.split_while(stack, fn {mod, fun, _, _} ->
             mod != :telemetry or fun not in [:do_execute, :execute]
           end) do
      Enum.find_value(frames, fn {m, f, a, _} ->
        if MapSet.member?(functions, {m, f, a}), do: {m, f, a}
      end)
    else
      _ -> nil
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
