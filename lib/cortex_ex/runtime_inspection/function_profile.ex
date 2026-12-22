defmodule CortexEx.RuntimeInspection.FunctionProfile do
  @moduledoc false
  @compile {:no_warn_undefined, :trace}
  @flags [:call, :arity, :return_to]

  def run(pid, target, duration, limit, caller) do
    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3) do
      session = :trace.session_create(:cortex_function_profile, self(), [])

      try do
        pattern = [{:_, [], [{:message, {:caller}}]}]

        if :trace.function(session, target, pattern, [:local]) > 0 do
          capabilities = %{
            own_time_us: enable(session, target, :call_time),
            allocated_words: enable(session, target, :call_memory)
          }

          monitor = Process.monitor(pid)
          cancel = Process.monitor(caller)
          start = now()

          if :trace.process(session, pid, true, @flags) == 1 do
            state = %{
              pid: pid,
              monitor: monitor,
              cancel: cancel,
              deadline: start + duration,
              limit: limit
            }

            {stop, calls, stack} = collect(state, 0, [], [])
            disable(session, pid)
            {:ok, report(session, pid, capabilities, stop, calls, stack, now() - start)}
          else
            {:error, "Process unavailable"}
          end
        else
          {:error, "No matching functions in loaded module"}
        end
      after
        :trace.session_destroy(session)
      end
    else
      {:error, "Isolated profiling requires Erlang/OTP 27 or newer"}
    end
  rescue
    ArgumentError -> {:error, "Cannot profile this function or process"}
  end

  # The PID may exit between the final call and disabling its flags.
  # Session counters remain readable after exit.
  defp disable(session, pid) do
    :trace.process(session, pid, false, @flags)
  rescue
    error in ArgumentError ->
      if Process.alive?(pid), do: reraise(error, __STACKTRACE__)
  end

  defp enable(session, target, metric) do
    :trace.function(session, target, true, [metric]) > 0
  rescue
    ArgumentError -> false
    ErlangError -> false
  end

  defp collect(%{limit: n}, n, stack, calls), do: {:limit, calls, stack}

  defp collect(%{pid: pid, monitor: monitor, cancel: cancel} = state, n, stack, calls) do
    remaining = state.deadline - now()

    if remaining > 0 do
      receive do
        {:trace, ^pid, :call, mfa, caller} ->
          parent =
            case stack do
              [{id, _, _} | _] -> id
              [] -> nil
            end

          entry = %{id: n + 1, parent_id: parent, function: mfa, caller: caller}
          collect(state, n + 1, [{n + 1, mfa, caller} | stack], [entry | calls])

        {:trace, ^pid, :return_to, destination} ->
          collect(state, n, unwind(stack, destination), calls)

        {:DOWN, ^monitor, :process, _, _} ->
          {:process_exit, calls, stack}

        {:DOWN, ^cancel, :process, _, _} ->
          {:cancelled, calls, stack}
      after
        remaining -> {:duration, calls, stack}
      end
    else
      {:duration, calls, stack}
    end
  end

  # Tail calls and exceptions can produce a single return for several frames.
  defp unwind([], _), do: []

  defp unwind([{_, _, destination} | rest], destination) do
    Enum.drop_while(rest, fn {_, mfa, caller} -> mfa != destination and caller == destination end)
  end

  defp unwind([_ | rest], destination), do: unwind(rest, destination)

  defp report(session, pid, capabilities, stop, calls, stack, elapsed) do
    open = MapSet.new(stack, &elem(&1, 1))

    functions =
      calls
      |> Enum.frequencies_by(& &1.function)
      |> Enum.map(fn {mfa, count} ->
        complete = not MapSet.member?(open, mfa)
        time = (complete and capabilities.own_time_us) && counter(session, pid, mfa, :call_time)

        memory =
          (complete and capabilities.allocated_words) && counter(session, pid, mfa, :call_memory)

        %{
          function: format(mfa),
          calls: count,
          complete: complete,
          own_time_us:
            case time do
              {^pid, ^count, s, us} -> s * 1_000_000 + us
              _ -> nil
            end,
          allocated_words:
            case memory do
              {^pid, ^count, words} -> words
              _ -> nil
            end
        }
      end)
      |> Enum.sort_by(&{-&1.calls, &1.function})

    tree =
      Enum.reverse(calls)
      |> Enum.map(fn call ->
        %{call | function: format(call.function), caller: format(call.caller)}
      end)

    %{
      pid: inspect(pid),
      elapsed_ms: elapsed,
      stop: stop,
      count: length(tree),
      capabilities: capabilities,
      functions: functions,
      call_tree: tree
    }
  end

  # OTP counters exclude nested traced functions. A fast producer can run past
  # the event limit before tracing stops. Never mix totals from different counts.
  defp counter(session, pid, mfa, metric) do
    case :trace.info(session, mfa, metric) do
      {^metric, rows} when is_list(rows) -> List.keyfind(rows, pid, 0)
      _ -> nil
    end
  end

  defp format({m, f, a}), do: Exception.format_mfa(m, f, a)
  defp format(_), do: nil
  defp now, do: System.monotonic_time(:millisecond)
end
