defmodule CortexEx.RuntimeInspection.CallLatency do
  @moduledoc false
  @compile {:no_warn_undefined, :trace}
  @event_limit 300

  # Called inside RuntimeInspection's monitored, heap-limited worker.
  def measure(pid, duration) do
    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3) do
      session = :trace.session_create(:cortex_ex_latency, self(), [])

      try do
        with :ok <- install(session),
             start = System.monotonic_time(),
             1 <-
               :trace.process(session, pid, true, [:receive, :call, :arity, :monotonic_timestamp]) do
          ref = Process.monitor(pid)
          deadline = start + System.convert_time_unit(duration, :millisecond, :native)
          state = %{pending: %{}, peak: 0, events: 0, samples: [], deferred: 0, unmatched: 0}
          {stop, state} = collect(pid, ref, deadline, state)
          elapsed = min(System.monotonic_time(), deadline) - start
          if stop != :process_exit, do: :trace.process(session, pid, false, [:all])
          {:ok, report(pid, stop, elapsed, state)}
        else
          0 -> {:error, "Process no longer available"}
          error -> error
        end
      after
        :trace.session_destroy(session)
      end
    else
      {:error, "Call latency requires Erlang/OTP 27 or newer"}
    end
  rescue
    ArgumentError -> {:error, "Cannot trace GenServer on this runtime"}
  end

  # Keep callback state and reply values out of trace events. The OTP internals
  # vary by release, so require all probes before enabling tracing on the PID.
  defp install(session) do
    from = :"$1"
    msg = [{:message, {{:"$1", {:caller}}}}]
    tag = {:element, 2, from}

    guard = [
      {:"=:=", {:size, from}, 2},
      {:is_pid, {:element, 1, from}},
      {:orelse, {:is_reference, tag},
       {:andalso, {:"=:=", {:hd, tag}, :alias}, {:is_reference, {:tl, tag}}}}
    ]

    # OTP 28 moved From in try_handle_call and collapsed the dispatch arguments.
    probes =
      if System.otp_release() == "27" do
        [
          {:try_handle_call, [:_, :_, from, :_]},
          {:handle_common_reply, [:_, :_, :_, from, :_, :_, :_, :_]},
          {:handle_common_reply, [:_, :_, :_, from, :_, :_, :_, :_, :_]}
        ]
      else
        [
          {:try_handle_call, [:_, :_, :_, from]},
          {:handle_common_reply, [:_, :_, :_, from, :_]},
          {:handle_common_reply, [:_, :_, :_, :_, from, :_]}
        ]
      end

    probes = [{:reply, [from, :_]} | probes]
    :trace.recv(session, [{[:_, :_, {:"$gen_call", from, :_}], guard, []}], [])

    if Enum.all?(probes, fn {fun, args} ->
         :trace.function(session, {:gen_server, fun, length(args)}, [{args, guard, msg}], [:local]) ==
           1
       end) do
      :ok
    else
      {:error, "Unsupported OTP gen_server implementation"}
    end
  end

  defp collect(_, _, _, %{events: @event_limit} = state), do: {:event_limit, state}

  defp collect(pid, ref, deadline, state) do
    remaining = deadline - System.monotonic_time()

    if remaining <= 0 do
      {:duration, state}
    else
      receive do
        {:trace_ts, ^pid, :receive, _, ts} when ts > deadline ->
          {:duration, state}

        {:trace_ts, ^pid, :call, _, _, ts} when ts > deadline ->
          {:duration, state}

        {:DOWN, ^ref, :process, ^pid, _} ->
          {:process_exit, state}

        {:trace_ts, ^pid, :receive, {:"$gen_call", from, request}, ts} ->
          # Never retain the request in the accumulator.
          pending = Map.put(state.pending, from, {label(request), ts, nil})
          next = %{state | pending: pending, peak: max(state.peak, map_size(pending))}
          collect(pid, ref, deadline, %{next | events: state.events + 1})

        {:trace_ts, ^pid, :call, {:gen_server, fun, _}, {from, caller}, ts} ->
          next = observe(fun, from, caller, ts, state)
          collect(pid, ref, deadline, %{next | events: state.events + 1})
      after
        System.convert_time_unit(remaining, :native, :millisecond) + 1 -> {:duration, state}
      end
    end
  end

  defp observe(:try_handle_call, from, _, ts, state) do
    case state.pending[from] do
      {op, arrival, nil} when ts >= arrival ->
        %{state | pending: Map.put(state.pending, from, {op, arrival, ts})}

      _ ->
        %{state | unmatched: state.unmatched + 1}
    end
  end

  # A manual reply can arrive while the callback is still running. Only count
  # automatic replies emitted by the OTP dispatch loop.
  defp observe(:reply, from, {:gen_server, fun, _}, ts, state)
       when fun in [:handle_msg, :reply] do
    case state.pending[from] do
      {op, arrival, start} when is_integer(start) and ts >= start ->
        sample = {op, start - arrival, ts - start}
        %{state | pending: Map.delete(state.pending, from), samples: [sample | state.samples]}

      _ ->
        state
    end
  end

  defp observe(:handle_common_reply, from, _, _, state) do
    if Map.has_key?(state.pending, from) do
      %{state | pending: Map.delete(state.pending, from), deferred: state.deferred + 1}
    else
      state
    end
  end

  defp observe(_, _, _, _, state), do: state

  defp label(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp label(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 and is_atom(elem(tuple, 0)),
    do: Atom.to_string(elem(tuple, 0))

  defp label(_), do: "<other>"

  defp report(pid, stop, elapsed, state) do
    operations =
      state.samples
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {name, samples} ->
        %{
          operation: name,
          count: length(samples),
          queue_us: stats(samples, 1),
          handling_us: stats(samples, 2)
        }
      end)
      |> Enum.sort_by(&{-&1.count, &1.operation})

    busy = Enum.reduce(state.samples, 0, fn {_, _, t}, acc -> t + acc end)

    %{
      pid: inspect(pid),
      stop: stop,
      elapsed_us: us(elapsed),
      events: state.events,
      completed: length(state.samples),
      incomplete: map_size(state.pending),
      without_direct_reply: state.deferred,
      unmatched_starts: state.unmatched,
      peak_in_flight: state.peak,
      completed_busy_pct: Float.round(100 * busy / max(elapsed, 1), 2),
      operations: operations
    }
  end

  defp stats(samples, index) do
    times = Enum.sort(Enum.map(samples, &us(elem(&1, index))))
    n = length(times)

    %{
      p50: Enum.at(times, div(n * 50 + 99, 100) - 1),
      p95: Enum.at(times, div(n * 95 + 99, 100) - 1),
      max: List.last(times)
    }
  end

  defp us(time), do: System.convert_time_unit(time, :native, :microsecond)
end
