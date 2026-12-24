defmodule CortexEx.Diagnostics.Supervisors do
  @moduledoc false
  # Reads each supervisor's own restart history. Only intensity, period and
  # restart times leave this module; the rest of the supervisor state does not.

  alias CortexEx.Diagnostics

  @call_timeout 100
  @max_supervisors 1_000
  # Copying the state or child list of a larger supervisor costs too much for a health check.
  @max_children 10_000

  @doc "Walks the supervision trees of the running applications, or of `roots`, within `budget_ms`."
  def collect(budget_ms, roots \\ nil) do
    deadline = System.monotonic_time(:millisecond) + budget_ms

    targets =
      case roots do
        nil -> app_roots()
        {:include_apps, observed} -> observed ++ app_roots()
        explicit -> explicit
      end

    acc =
      walk(targets, deadline, MapSet.new(), %{
        supervisors: [],
        checked: 0,
        skipped: 0,
        unsupported: 0
      })

    Map.put(acc, :complete, acc.skipped == 0)
  catch
    _, _ -> %{supervisors: [], checked: 0, skipped: 0, unsupported: 0, complete: false}
  end

  defp app_roots do
    :application.which_applications(@call_timeout)
    |> Task.async_stream(fn {app, _, _} -> :application.get_supervisor(app) end,
      timeout: @call_timeout,
      on_timeout: :kill_task,
      max_concurrency: 8
    )
    |> Enum.flat_map(fn
      {:ok, {:ok, pid}} when is_pid(pid) -> [pid]
      _ -> []
    end)
  end

  defp walk([], _deadline, _seen, acc), do: acc

  defp walk([sup | rest], deadline, seen, acc) do
    cond do
      MapSet.member?(seen, sup) ->
        walk(rest, deadline, seen, acc)

      acc.checked >= @max_supervisors or System.monotonic_time(:millisecond) >= deadline ->
        %{acc | skipped: acc.skipped + 1 + length(rest)}

      true ->
        seen = MapSet.put(seen, sup)

        case inspect_supervisor(sup) do
          {:ok, info, children} ->
            acc = %{acc | checked: acc.checked + 1, supervisors: [info | acc.supervisors]}
            walk(rest ++ children, deadline, seen, acc)

          :skip ->
            walk(rest, deadline, seen, %{acc | skipped: acc.skipped + 1})

          :unsupported ->
            walk(rest, deadline, seen, %{acc | unsupported: acc.unsupported + 1})
        end
    end
  end

  # A child declared as :supervisor may be anything (a supervisor_bridge, or a
  # GenServer with a wrong child spec). A call it doesn't handle can crash it,
  # so only processes started by :supervisor get calls.
  defp inspect_supervisor(sup) do
    if supervisor?(sup), do: read_supervisor(sup), else: :unsupported
  end

  @doc false
  def supervisor?(pid) do
    match?({:supervisor, _, _}, initial_call(pid))
  end

  defp initial_call(pid) do
    case Process.info(pid, {:dictionary, :"$initial_call"}) do
      {_, call} -> call
      nil -> nil
    end
  rescue
    # {:dictionary, key} needs OTP 26; older releases read the whole dictionary.
    ArgumentError ->
      with {:dictionary, dict} <- Process.info(pid, :dictionary),
           {_, call} <- List.keyfind(dict, :"$initial_call", 0) do
        call
      else
        _ -> nil
      end
  end

  defp read_supervisor(sup) do
    counts = sup |> GenServer.call(:count_children, @call_timeout) |> Map.new()
    active = Map.get(counts, :active, 0)

    with true <- active <= @max_children,
         {:ok, intensity, period, restarts, module} <-
           parse_state(:sys.get_state(sup, @call_timeout)) do
      children =
        if Map.get(counts, :supervisors, 0) > 0 do
          for {_, pid, :supervisor, _} <- GenServer.call(sup, :which_children, @call_timeout),
              is_pid(pid),
              do: pid
        else
          []
        end

      name =
        case Process.info(sup, :registered_name) do
          {:registered_name, name} when is_atom(name) and name != [] -> name
          _ -> module
        end

      info = %{
        pid: sup,
        name: name,
        intensity: intensity,
        period: period,
        restarts: restarts,
        active_children: active
      }

      {:ok, info, children}
    else
      _ -> :skip
    end
  catch
    _, _ -> :skip
  end

  @doc false
  def parse_state(%{
        __struct__: DynamicSupervisor,
        max_restarts: intensity,
        max_seconds: period,
        restarts: restarts,
        mod: module
      }),
      do: {:ok, intensity, period, restarts, module}

  # :supervisor's #state{} begins with name, strategy, children, dynamics,
  # intensity, period and restarts in every OTP release this library supports.
  def parse_state(state)
      when is_tuple(state) and tuple_size(state) >= 8 and elem(state, 0) == :state do
    {intensity, period, restarts} = {elem(state, 5), elem(state, 6), elem(state, 7)}

    module =
      case elem(state, 1) do
        {_, module} when is_atom(module) -> module
        _ -> nil
      end

    if is_integer(intensity) and is_integer(period) and is_list(restarts),
      do: {:ok, intensity, period, restarts, module},
      else: :error
  end

  def parse_state(_), do: :error

  @doc "Supervisors that restarted at least half as often as their intensity allows."
  def findings(supervisors, now_s \\ :erlang.monotonic_time(:second)) do
    for s <- supervisors,
        s.intensity > 0,
        recent = Enum.count(s.restarts, &(is_integer(&1) and now_s - &1 <= s.period)),
        recent > 0 and recent * 2 >= s.intensity do
      evidence = %{
        pid: inspect(s.pid),
        name: if(s.name, do: inspect(s.name)),
        restarts_in_period: recent,
        intensity: s.intensity,
        period_seconds: s.period,
        active_children: s.active_children
      }

      Diagnostics.finding(
        :supervisor_restarts,
        recent >= s.intensity,
        evidence,
        "Use supervisor_restarts and recent_errors with this supervisor_pid to investigate child failures. " <>
          "At intensity, one more restart within the period makes the supervisor give up.",
        recent * 2 / s.intensity
      )
    end
  end
end
