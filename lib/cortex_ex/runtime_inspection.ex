defmodule CortexEx.RuntimeInspection do
  @moduledoc false

  # Isolated trace sessions arrived in OTP 27. Never fall back to global tracing.
  @compile {:no_warn_undefined, :trace}
  @interval 10

  def run(pid, duration, operation) do
    # A separate tracer keeps events out of the MCP handler's mailbox.
    parent = self()
    token = make_ref()

    {worker, monitor} =
      :erlang.spawn_opt(
        fn ->
          result =
            :global.trans(
              {__MODULE__, self()},
              fn ->
                case operation do
                  {:profile_functions, target, limit} ->
                    CortexEx.RuntimeInspection.FunctionProfile.run(
                      pid,
                      target,
                      duration,
                      limit,
                      parent
                    )

                  :scheduler_time ->
                    CortexEx.RuntimeInspection.Schedulers.measure(duration, parent)

                  {:long_schedules, threshold} ->
                    CortexEx.RuntimeInspection.Schedulers.watch(duration, threshold, parent)

                  _ ->
                    inspect_target(pid, duration, operation)
                end
              end,
              [node()],
              0
            )

          send(parent, {token, result})
        end,
        [:monitor, {:max_heap_size, %{size: 500_000, kill: true, error_logger: false}}]
      )

    receive do
      {^token, result} ->
        Process.demonitor(monitor, [:flush])

        if result == :aborted,
          do: {:error, "A runtime inspection is already running"},
          else: result

      {:DOWN, ^monitor, :process, ^worker, _} ->
        {:error, "Runtime inspection interrupted"}
    after
      duration + 1000 ->
        Process.exit(worker, :kill)
        Process.demonitor(monitor, [:flush])
        {:error, "Runtime inspection timed out"}
    end
  end

  defp inspect_target(nil, duration, {mode, id}) when mode in [:socket_tuning, :port_info],
    do: CortexEx.Diagnostics.Sockets.run(mode, duration, id)

  defp inspect_target(nil, duration, {:trace_port, id}),
    do: CortexEx.RuntimeInspection.PortTrace.run(id, duration)

  defp inspect_target(nil, duration, :bandit_watch),
    do: CortexEx.RuntimeInspection.BanditWatch.run(duration)

  defp inspect_target(nil, duration, {:telemetry_handlers_watch, event}) do
    CortexEx.RuntimeInspection.HandlerWatch.run(event, duration)
  end

  defp inspect_target(pid, duration, :binary_leak) do
    CortexEx.Diagnostics.BinaryRefs.scan(pid, duration)
  end

  defp inspect_target(pid, timeout, :force_gc) do
    ref = make_ref()
    :async = :erlang.garbage_collect(pid, type: :major, async: ref)

    receive do
      {:garbage_collect, ^ref, true} ->
        {:ok, %{pid: inspect(pid), type: :major, completed: true}}

      {:garbage_collect, ^ref, false} ->
        {:error, "Process exited before garbage collection"}
    after
      timeout -> {:error, "GC requested but completion is unknown. The request may still run."}
    end
  end

  defp inspect_target(pid, duration, :call_latency) do
    CortexEx.RuntimeInspection.CallLatency.measure(pid, duration)
  end

  defp inspect_target(pid, duration, :profile) do
    start = now()
    samples = sample(pid, start + duration, [])

    case samples do
      [] ->
        {:error, "Process no longer available"}

      [last | _] ->
        first = List.last(samples)

        frequencies =
          samples |> Enum.frequencies_by(& &1.frame) |> Enum.sort_by(&elem(&1, 1), :desc)

        {:ok,
         %{
           pid: inspect(pid),
           elapsed_ms: now() - start,
           samples: length(samples),
           reductions_delta: last.reductions - first.reductions,
           statuses: Enum.frequencies_by(samples, & &1.status),
           top_functions:
             for(
               {frame, n} <- Enum.take(frequencies, 10),
               do: %{function: inspect(frame), samples: n}
             )
         }}
    end
  end

  defp inspect_target(nil, duration, {:hot_spots, limit}) do
    CortexEx.RuntimeInspection.HotSpots.measure(duration, limit, @interval)
  end

  defp inspect_target(pid, duration, {:trace, mfa, limit}) do
    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3) do
      session = :trace.session_create(:cortex_ex_calls, self(), [])

      try do
        pattern = [{:_, [], [{:message, {:caller}}]}]

        with 1 <- :trace.function(session, mfa, pattern, [:local]),
             1 <- :trace.process(session, pid, true, [:call, :arity, :monotonic_timestamp]) do
          monitor = Process.monitor(pid)
          start = System.monotonic_time()
          {stop, events} = receive_calls(pid, monitor, mfa, start, now() + duration, limit, [])

          {:ok,
           %{
             pid: inspect(pid),
             target: inspect(mfa),
             stop: stop,
             count: length(events),
             calls: Enum.reverse(events)
           }}
        else
          _ -> {:error, "Function or process unavailable"}
        end
      after
        :trace.session_destroy(session)
      end
    else
      {:error, "Isolated tracing requires Erlang/OTP 27 or newer"}
    end
  rescue
    ArgumentError -> {:error, "Cannot trace this function or process"}
  end

  defp receive_calls(_, _, _, _, _, 0, events), do: {:limit, events}

  defp receive_calls(pid, monitor, mfa, start, deadline, left, events) do
    remaining = deadline - now()

    if remaining <= 0 do
      {:duration, events}
    else
      receive do
        {:trace_ts, ^pid, :call, ^mfa, caller, timestamp} ->
          event = %{
            offset_us: System.convert_time_unit(max(timestamp - start, 0), :native, :microsecond),
            caller: inspect(caller)
          }

          receive_calls(pid, monitor, mfa, start, deadline, left - 1, [event | events])

        {:DOWN, ^monitor, :process, ^pid, _} ->
          {:process_exit, events}
      after
        remaining -> {:duration, events}
      end
    end
  end

  defp sample(pid, deadline, acc) do
    remaining = deadline - now()

    if remaining <= 0 do
      acc
    else
      case Process.info(pid, [:current_function, :reductions, :status]) do
        nil ->
          acc

        info ->
          entry = %{
            frame: info[:current_function],
            reductions: info[:reductions],
            status: info[:status]
          }

          Process.sleep(min(@interval, remaining))
          sample(pid, deadline, [entry | acc])
      end
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
