defmodule CortexEx.RuntimeInspection.EventTrace do
  @moduledoc false
  @compile {:no_warn_undefined, :trace}
  @burst 50
  @window_ms 10
  @event_limit 1000

  def run(pid, duration, mode, limit, caller) do
    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3) do
      session = :trace.session_create(:cortex_ex_events, self(), [])

      try do
        monitor = Process.monitor(pid)
        cancel = Process.monitor(caller)

        with {:ok, flags} <- install(session, mode),
             initial = if(mode == :messages, do: queue_length(pid)),
             start = System.monotonic_time(),
             1 <- :trace.process(session, pid, true, [:monotonic_timestamp | flags]) do
          context = %{
            pid: pid,
            monitor: monitor,
            cancel: cancel,
            limit: limit,
            start: start,
            deadline: start + System.convert_time_unit(duration, :millisecond, :native)
          }

          {stop, state} =
            collect(context, %{seen: 0, count: 0, calls: [], senders: %{}, recent: :queue.new()})

          elapsed = System.monotonic_time() - start
          {stop, state, elapsed, initial}
        else
          _ -> {:error, "Function or process unavailable"}
        end
      after
        :trace.session_destroy(session)
      end
      |> report(pid, mode)
    else
      {:error, "Isolated tracing requires Erlang/OTP 27 or newer"}
    end
  rescue
    ArgumentError -> {:error, "Cannot trace this function or process"}
  end

  # Only enable receive tracing on the destination. OTP supplies the message
  # alongside the sender. Never retain the message in our state.
  defp install(session, :messages) do
    1 = :trace.recv(session, [{[:_, :"$1", :_], [], [{:message, :"$1"}]}], [])
    {:ok, [:receive]}
  end

  defp install(session, {mode, mfa}) do
    actions =
      case mode do
        :trace -> [{:message, {:caller}}]
        :exceptions -> [{:exception_trace}]
      end

    with 1 <- :trace.function(session, mfa, [{:_, [], actions}], [:local]),
         do: {:ok, [:call, :arity]}
  end

  defp collect(%{limit: limit}, %{count: limit} = state), do: {:limit, state}
  defp collect(_, %{seen: @event_limit} = state), do: {:event_limit, state}

  defp collect(%{pid: pid, monitor: monitor, cancel: cancel} = ctx, state) do
    remaining = ctx.deadline - System.monotonic_time()

    if remaining > 0 do
      receive do
        {:trace_ts, ^pid, :receive, _, sender, ts} ->
          record(ctx, state, ts, {:sender, sender})

        {:trace_ts, ^pid, :call, _, caller, ts} ->
          record(ctx, state, ts, {:caller, caller})

        {:trace_ts, ^pid, :exception_from, _, {class, _}, ts} ->
          record(ctx, state, ts, {:exception, class})

        # Count entries and normal returns against the safety budget too.
        {:trace_ts, ^pid, :call, _, ts} ->
          record(ctx, state, ts, :skip)

        {:trace_ts, ^pid, :return_from, _, _, ts} ->
          record(ctx, state, ts, :skip)

        {:DOWN, ^monitor, :process, _, _} ->
          {:process_exit, state}

        {:DOWN, ^cancel, :process, _, _} ->
          {:cancelled, state}
      after
        System.convert_time_unit(remaining, :native, :millisecond) + 1 -> {:duration, state}
      end
    else
      {:duration, state}
    end
  end

  defp record(ctx, state, ts, event) do
    if ts >= ctx.deadline do
      {:duration, state}
    else
      recent = :queue.in(ts, state.recent)
      recent = if state.seen >= @burst, do: :queue.drop(recent), else: recent
      state = add(%{state | recent: recent, seen: state.seen + 1}, event, ts - ctx.start)

      if state.seen >= @burst and
           ts - :queue.get(recent) <= System.convert_time_unit(@window_ms, :millisecond, :native) do
        {:rate_limit, state}
      else
        collect(ctx, state)
      end
    end
  end

  defp add(state, :skip, _), do: state

  defp add(state, {:sender, sender}, _) do
    key = if is_pid(sender) or is_port(sender), do: inspect(sender), else: "unknown"
    %{state | count: state.count + 1, senders: Map.update(state.senders, key, 1, &(&1 + 1))}
  end

  defp add(state, event, offset) do
    data =
      case event do
        {:caller, caller} -> %{caller: inspect(caller)}
        {:exception, class} -> %{class: class}
      end

    entry =
      Map.put(data, :offset_us, System.convert_time_unit(max(offset, 0), :native, :microsecond))

    %{state | count: state.count + 1, calls: [entry | state.calls]}
  end

  defp report({:error, _} = error, _, _), do: error

  defp report({stop, state, elapsed, initial}, pid, mode) do
    final = if mode == :messages, do: queue_length(pid)
    us = System.convert_time_unit(elapsed, :native, :microsecond)

    base = %{
      pid: inspect(pid),
      stop: stop,
      count: state.count,
      elapsed_us: us,
      events_seen: state.seen,
      rate_limit: %{events: @burst, window_ms: @window_ms}
    }

    details =
      case mode do
        :messages ->
          ranked =
            state.senders
            |> Enum.sort_by(fn {sender, count} -> {-count, sender} end)
            |> Enum.take(10)
            |> Enum.map(fn {sender, count} -> %{sender: sender, count: count} end)

          %{
            top_senders: ranked,
            distinct_senders: map_size(state.senders),
            initial_queue: initial,
            final_queue: final,
            queue_delta: if(initial && final, do: final - initial),
            messages_per_second: if(us > 0, do: Float.round(state.count * 1_000_000 / us, 2))
          }

        {:trace, mfa} ->
          %{target: inspect(mfa), calls: Enum.reverse(state.calls)}

        {:exceptions, mfa} ->
          %{target: inspect(mfa), exceptions: Enum.reverse(state.calls)}
      end

    {:ok, Map.merge(base, details)}
  end

  defp queue_length(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> n
      nil -> nil
    end
  end
end
