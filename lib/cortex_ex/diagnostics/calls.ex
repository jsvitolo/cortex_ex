defmodule CortexEx.Diagnostics.Calls do
  @moduledoc false
  # Who waits on whom. A process blocked in a GenServer call sits in
  # :gen.do_call/4 and monitors the callee for the length of the call.

  alias CortexEx.Diagnostics

  @waiters_warning 10
  @waiters_critical 100

  @doc "Maps each process waiting in a call to the process it calls, when that is unambiguous."
  def edges(infos) do
    for {pid, info} <- infos, waiting?(info), target = target(pid), into: %{}, do: {pid, target}
  end

  defp waiting?(%{current_location: {:gen, :do_call, _, _}}), do: true
  defp waiting?(%{current_function: {:gen, :do_call, _}}), do: true
  defp waiting?(_), do: false

  # A caller that also monitors other processes is skipped rather than guessed.
  defp target(pid) do
    with {:monitors, monitors} <- Process.info(pid, :monitors),
         [target] <- monitors |> Enum.map(&monitored/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      target
    else
      _ -> nil
    end
  end

  defp monitored({:process, pid}) when is_pid(pid), do: pid
  defp monitored({:process, {name, n}}) when n == node(), do: Process.whereis(name)
  defp monitored(_), do: nil

  @doc """
  Processes many others are waiting on, and cycles of calls. With `before`,
  a cycle counts only if every edge was also there in the first sample.
  """
  def findings(edges, before, current) do
    waited =
      for {target, callers} <- Enum.group_by(edges, &elem(&1, 1), &elem(&1, 0)),
          length(callers) >= @waiters_warning do
        evidence =
          describe(target, current)
          |> Map.merge(%{
            waiting_callers: length(callers),
            callers_sample: callers |> Enum.sort() |> Enum.take(5) |> Enum.map(&inspect/1)
          })

        evidence =
          if before,
            do:
              Map.put(
                evidence,
                :waiting_in_both_samples,
                Enum.count(callers, &(before[&1] == target))
              ),
            else: evidence

        Diagnostics.finding(
          :waited_on,
          length(callers) >= @waiters_critical,
          evidence,
          "Many callers are blocked on this process. Check what its handle_call does with process_info and whether it calls slow services.",
          length(callers) / @waiters_warning
        )
      end

    stable = if before, do: Map.filter(edges, fn {c, t} -> before[c] == t end), else: edges

    deadlocks =
      for cycle <- cycles(stable) do
        members = Enum.map(cycle, &describe(&1, current))

        Diagnostics.finding(
          :call_deadlock,
          true,
          %{pid: hd(members).pid, cycle: members},
          "These processes call each other in a cycle, so each call blocks until it times out. Check each handle_call for a call back into the caller.",
          10.0
        )
      end

    deadlocks ++ waited
  end

  @doc false
  def cycles(edges) do
    edges
    |> Map.keys()
    |> Enum.flat_map(&follow(&1, edges, []))
    |> Enum.uniq()
  end

  defp follow(pid, edges, path) do
    cond do
      pid in path ->
        cycle = path |> Enum.reverse() |> Enum.drop_while(&(&1 != pid))
        min = Enum.min(cycle)
        {head, tail} = Enum.split_while(cycle, &(&1 != min))
        [tail ++ head]

      Map.has_key?(edges, pid) ->
        follow(Map.fetch!(edges, pid), edges, [pid | path])

      true ->
        []
    end
  end

  defp describe(pid, current) do
    info =
      current[pid] ||
        case Process.info(pid, [:registered_name, :current_function, :message_queue_len]) do
          nil -> %{}
          list -> Map.new(list)
        end

    %{
      pid: inspect(pid),
      name:
        case info[:registered_name] do
          name when is_atom(name) and name != [] -> inspect(name)
          _ -> nil
        end,
      current_function:
        case Diagnostics.current_function(info) do
          nil -> nil
          mfa -> inspect(mfa)
        end,
      message_queue_len: info[:message_queue_len]
    }
  end
end
