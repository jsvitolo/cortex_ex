defmodule CortexEx.RestartTracker do
  @moduledoc false
  use GenServer

  @filter :cortex_ex_supervisor_reports
  @capacity 500
  @retention 3600

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    # The Elixir translator may suppress SASL reports before handlers see them.
    # Observe the structured event and leave all existing filtering intact.
    :logger.remove_primary_filter(@filter)
    counters = :atomics.new(2, [])
    :ok = :logger.add_primary_filter(@filter, {&__MODULE__.observe/2, {self(), counters}})
    Process.send_after(self(), :expire, 60_000)
    {:ok, %{events: :queue.new(), counters: counters}}
  end

  @impl true
  def terminate(_, _), do: :logger.remove_primary_filter(@filter)

  def observe(
        %{
          msg: {:report, %{label: {:supervisor, context}, report: report}},
          meta: %{pid: sup, domain: [:otp, :sasl | _], time: time}
        },
        {owner, counters}
      )
      when context in [:child_terminated, :start_error, :shutdown] and sup == self() and
             is_integer(time) and is_list(report) do
    with ^context <- report[:errorContext],
         offender when is_list(offender) <- report[:offender],
         true <- context != :shutdown or report[:reason] == :reached_max_restart_intensity do
      event = project(sup, time, context, offender, report[:reason])

      if :atomics.add_get(counters, 1, 1) <= @capacity do
        send(owner, {:report, event})
      else
        :atomics.sub(counters, 1, 1)
        :atomics.add(counters, 2, 1)
      end
    end

    :ignore
  catch
    _, _ -> :ignore
  end

  def observe(_, _), do: :ignore

  defp project(sup, time, context, offender, reason) do
    child =
      case offender[:pid] do
        {:restarting, pid} when is_pid(pid) -> pid
        pid when is_pid(pid) -> pid
        _ -> nil
      end

    module =
      case offender[:mfargs] do
        {m, _, _} when is_atom(m) -> m
        _ -> nil
      end

    policy = offender[:restart_type]
    {cause, stack} = cause(reason)

    %{
      supervisor: sup,
      child: child,
      at: DateTime.from_unix!(time, :microsecond),
      evidence: :otp_supervisor_report,
      context: context,
      module: module,
      restart: if(policy in [:temporary, :transient, :permanent], do: policy),
      cause: cause,
      stack: stack
    }
  end

  # Never copy child specs, argument lists, exception messages or process state.
  defp cause({reason, frames}) when is_list(frames) do
    stack =
      for {mod, fun, arity, info} <- Enum.take(frames, 12), is_atom(mod), is_atom(fun) do
        line = if is_list(info), do: info[:line]

        %{
          module: mod,
          function: fun,
          arity: if(is_integer(arity), do: arity),
          line: if(is_integer(line), do: line)
        }
      end

    {reason_type(reason), stack}
  end

  defp cause(reason), do: {reason_type(reason), []}
  defp reason_type(%{__exception__: true, __struct__: type}) when is_atom(type), do: type
  defp reason_type(reason) when is_atom(reason), do: reason
  defp reason_type({type, _}) when is_atom(type), do: type
  defp reason_type(_), do: :other

  @impl true
  def handle_info({:report, event}, state) do
    :atomics.sub(state.counters, 1, 1)
    events = :queue.in(event, state.events)
    events = if :queue.len(events) > @capacity, do: :queue.drop(events), else: events
    {:noreply, %{state | events: events}}
  end

  def handle_info(:expire, state) do
    Process.send_after(self(), :expire, 60_000)
    cutoff = DateTime.add(DateTime.utc_now(), -@retention, :second)

    {:noreply,
     %{state | events: :queue.filter(&(DateTime.compare(&1.at, cutoff) != :lt), state.events)}}
  end

  @impl true
  def handle_call(:clear, _, state), do: {:reply, :ok, %{state | events: :queue.new()}}

  def handle_call({:reports, seconds, sup, child, detail}, _, state) do
    cutoff = DateTime.add(DateTime.utc_now(), -seconds, :second)

    events =
      for e <- :queue.to_list(state.events),
          DateTime.compare(e.at, cutoff) != :lt,
          is_nil(sup) or sup == e.supervisor,
          is_nil(child) or child == e.child do
        if detail, do: e, else: Map.drop(e, [:cause, :stack])
      end

    {:reply,
     %{
       events: events,
       buffer_full: :queue.len(state.events) == @capacity,
       dropped: :atomics.get(state.counters, 2)
     }, state}
  end

  def reports(seconds, sup, child, detail),
    do: GenServer.call(__MODULE__, {:reports, seconds, sup, child, detail}, 250)

  def clear, do: GenServer.call(__MODULE__, :clear)

  # No supervisor state reads on the periodic recorder path.
  def sample do
    %{events: events} = GenServer.call(__MODULE__, {:reports, 60, nil, nil, false}, 50)

    counts =
      for e <- events,
          e.context == :child_terminated,
          e.restart in [:permanent, :transient],
          do: e.supervisor

    peak = counts |> Enum.frequencies() |> Map.values() |> Enum.max(fn -> 0 end)

    %{
      terminations: length(counts),
      peak_per_supervisor: peak,
      intensity_exceeded: Enum.count(events, &(&1.context == :shutdown))
    }
  catch
    :exit, _ -> nil
  end
end
