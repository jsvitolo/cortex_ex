defmodule CortexEx.MCP.Tools.Restarts do
  @moduledoc false
  alias CortexEx.{Diagnostics, LoggerBackend, RestartTracker}
  alias CortexEx.Diagnostics.Supervisors
  alias CortexEx.MCP.Tools.Runtime

  @props %{
    supervisor_pid: %{
      type: "string",
      description: "Local supervisor PID, including a previous instance"
    },
    child_pid: %{type: "string", description: "Exact local child PID from a supervisor report"},
    window_seconds: %{type: "integer", minimum: 1, maximum: 3600, default: 300},
    limit: %{type: "integer", minimum: 1, maximum: 50, default: 20}
  }

  def tools do
    [
      tool(
        "supervisor_restarts",
        :read,
        "Compare live supervisor restart intensity with recent OTP child reports. Termination reports do not prove a successful restart."
      ),
      tool(
        "recent_errors",
        :read_data,
        "Inspect direct supervisor failure reasons and stack frames, correlated child log groups and configured log file paths. PID and time matches alone do not establish causation."
      )
    ]
  end

  defp tool(name, access, description) do
    %{
      name: name,
      access: access,
      description: description,
      inputSchema: %{type: "object", additionalProperties: false, properties: @props},
      callback: &run(access, &1)
    }
  end

  defp run(_, args) when not is_map(args), do: {:error, "Expected an object"}

  defp run(access, args) do
    seconds = Map.get(args, "window_seconds", 300)
    limit = Map.get(args, "limit", 20)

    with true <- Map.keys(args) -- ~w(supervisor_pid child_pid window_seconds limit) == [],
         true <- seconds in 1..3600 and limit in 1..50,
         {:ok, sup} <- pid(args, "supervisor_pid"),
         {:ok, child} <- pid(args, "child_pid") do
      data = RestartTracker.reports(seconds, sup, child, access == :read_data)
      events = Enum.sort_by(Enum.reverse(data.events), & &1.at, {:desc, DateTime})
      selected = Enum.take(events, limit)

      info =
        case access do
          :read -> live(sup, child, events, limit)
          :read_data -> details(selected, seconds, sup, child, limit)
        end

      result = Map.merge(Map.drop(data, [:events]), info)

      Jason.encode(
        Map.merge(result, %{
          window_seconds: seconds,
          matched: length(events),
          reports: Enum.map(selected, &display/1)
        })
      )
    else
      _ -> {:error, "Expected local PIDs, window_seconds 1..3600 and limit 1..50"}
    end
  catch
    :exit, _ -> {:error, "Restart diagnostics unavailable"}
  end

  defp pid(args, key) do
    case Map.fetch(args, key) do
      :error ->
        {:ok, nil}

      {:ok, str} when is_binary(str) and byte_size(str) <= 64 ->
        case Runtime.parse_pid(str) do
          p when is_pid(p) and node(p) == node() -> {:ok, p}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp display(e) do
    %{e | supervisor: inspect(e.supervisor), child: if(e.child, do: inspect(e.child))}
  end

  defp live(sup, child, events, limit) do
    roots =
      cond do
        sup -> [sup]
        child -> events |> Enum.map(& &1.supervisor) |> Enum.uniq()
        true -> nil
      end

    groups = Enum.group_by(events, & &1.supervisor)

    task =
      Task.async(fn ->
        targets = roots || {:include_apps, Map.keys(groups)}
        Supervisors.collect(300, targets)
      end)

    scan = Diagnostics.await_supervisors(task)
    now = :erlang.monotonic_time(:second)
    live = Map.new(scan.supervisors, &{&1.pid, &1})

    rows =
      for p <- Enum.uniq(Map.keys(groups) ++ Map.keys(live)),
          is_nil(roots) or p in roots,
          reports = Map.get(groups, p, []),
          intensity <- [intensity(live[p], now)],
          reports != [] or sup == p or (intensity[:restarts] || 0) > 0 do
        failures = Enum.filter(reports, &(&1.context == :child_terminated))
        first = List.last(failures)

        %{
          supervisor: inspect(p),
          live: intensity,
          termination_reports: length(failures),
          first_observed_child: if(first && first.child, do: inspect(first.child)),
          intensity_exceeded: Enum.any?(reports, &(&1.context == :shutdown))
        }
      end

    %{
      coverage: Map.delete(scan, :supervisors),
      supervisors:
        rows
        |> Enum.sort_by(
          &{&1.intensity_exceeded, &1.live[:restarts] || 0, &1.termination_reports},
          :desc
        )
        |> Enum.take(limit)
    }
  end

  defp intensity(nil, _), do: nil

  defp intensity(s, now) do
    count = Enum.count(s.restarts, &(is_integer(&1) and (now - &1) in 0..s.period))

    %{
      name: if(s.name, do: inspect(s.name)),
      restarts: count,
      limit: s.intensity,
      period_seconds: s.period,
      remaining: max(0, s.intensity - count),
      at_limit: count >= s.intensity
    }
  end

  defp details(events, seconds, sup, child, limit) do
    logs = GenServer.call(LoggerBackend, :restart_logs, 250)
    cutoff = DateTime.add(DateTime.utc_now(), -seconds, :second)
    logs = Enum.filter(logs, &(DateTime.compare(&1.timestamp, cutoff) != :lt))
    by_pid = Enum.group_by(logs, & &1.pid)

    links =
      for e <- events, e.context == :child_terminated, is_pid(e.child) do
        matches =
          Enum.filter(Map.get(by_pid, inspect(e.child), []), fn log ->
            DateTime.diff(e.at, log.timestamp, :microsecond) in 0..2_000_000
          end)

        %{
          supervisor: inspect(e.supervisor),
          child: inspect(e.child),
          at: e.at,
          evidence: :same_child_pid_and_time,
          groups: groups(matches, 5)
        }
      end

    recent =
      cond do
        sup -> []
        child -> Map.get(by_pid, inspect(child), [])
        true -> logs
      end

    %{correlations: links, recent_log_groups: groups(recent, limit), log_files: log_files()}
  end

  defp groups(entries, limit) do
    entries
    |> Enum.group_by(&Map.take(&1, [:pid, :level, :module, :function]))
    |> Enum.map(fn {key, rows} ->
      Map.merge(key, %{
        count: length(rows),
        last_seen: Enum.max_by(rows, & &1.timestamp, DateTime).timestamp
      })
    end)
    |> Enum.sort_by(& &1.last_seen, {:desc, DateTime})
    |> Enum.take(limit)
  end

  defp log_files do
    paths =
      for %{module: :logger_std_h, config: %{file: path}} <- :logger.get_handler_config(),
          is_list(path) or is_binary(path),
          do: to_string(path)

    paths |> Enum.uniq() |> Enum.take(20)
  end
end
