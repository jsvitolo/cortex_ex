defmodule CortexEx.Diagnostics.Conclusions do
  @moduledoc false

  alias CortexEx.{RequestTracker, ErrorTracker, LoggerBackend, TelemetryTracker}

  @window 60
  @sources [
    requests: RequestTracker,
    errors: ErrorTracker,
    telemetry: TelemetryTracker,
    logs: LoggerBackend,
    oban: Oban
  ]

  def enrich(%{findings: []} = report),
    do: Map.merge(report, %{conclusions: [], unavailable_sources: []})

  def enrich(report) do
    now = DateTime.utc_now()
    # A busy tracker may itself be the process under investigation.
    samples =
      Task.async_stream(@sources, &sample/1,
        timeout: 150,
        on_timeout: :kill_task,
        max_concurrency: length(@sources)
      )

    data =
      for {{source, _}, result} <- Enum.zip(@sources, samples), into: %{} do
        case result do
          {:ok, events} -> {source, events}
          _ -> {source, :unavailable}
        end
      end

    unavailable = for {source, :unavailable} <- data, do: source

    report
    |> Map.put(:unavailable_sources, Enum.sort(unavailable))
    |> Map.put(:conclusions, build(report.findings, Map.drop(data, unavailable), now))
  end

  defp sample({source, module}) do
    if source == :oban do
      if Code.ensure_loaded?(module) and function_exported?(module, :check_all_queues, 0) and
           Process.whereis(Oban.Registry) do
        apply(module, :check_all_queues, [])
      else
        []
      end
    else
      GenServer.call(module, :diagnostic_sample, 100)
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  @doc false
  def recent_logs do
    now = DateTime.utc_now()
    start = DateTime.add(now, -@window)

    case sample({:logs, LoggerBackend}) do
      :unavailable ->
        %{status: :unavailable}

      events ->
        recent = Enum.filter(events, &within?(&1, start, now))
        %{status: :ok, window_seconds: @window, counts: Enum.frequencies_by(recent, & &1.level)}
    end
  end

  def build([], _, _), do: []

  def build(findings, data, now) do
    start = DateTime.add(now, -@window)
    baseline = DateTime.add(start, -@window)
    pids = for %{evidence: %{pid: pid}} <- findings, do: pid

    signals =
      [
        requests: changes(data[:requests] || [], :endpoint, baseline, start, now),
        errors: changes(data[:errors] || [], :exception, baseline, start, now),
        logs: log_counts(data[:logs] || [], pids, start, now),
        oban: queues(data[:oban] || [])
      ] ++ telemetry(data[:telemetry] || [], start, now)

    signals = for {source, items} <- signals, items != [], into: %{}, do: {source, items}

    if map_size(signals) == 0 do
      []
    else
      # Keep shared context once, without attributing every signal to every PID.
      [
        %{
          relationship: :temporal_overlap,
          summary: describe(hd(findings), signals),
          window_start: start,
          window_end: now,
          baseline_start: baseline,
          sources: [:diagnose | Enum.sort(Map.keys(signals))],
          beam: Enum.map(findings, &summary/1),
          signals: signals,
          next_step:
            "Compare repeated samples. Only matching log PIDs link directly to a process. Timing alone does not prove a cause."
        }
      ]
    end
  end

  defp describe(%{type: type, evidence: evidence}, signals) do
    subject = evidence[:name] || evidence[:pid] || "BEAM"

    details =
      for {source, items} <- Enum.sort(signals) do
        case {source, items} do
          {:requests, [r | _]} ->
            "#{r.endpoint} p95 #{r.p95_ms} ms"

          {:errors, [e | _]} ->
            "#{e.count} #{e.exception} errors"

          {:logs, [l | _]} ->
            "#{l.count} #{l.level} logs for #{l.pid}"

          {:oban, [q | _]} ->
            "Oban #{q.queue} #{q.running}/#{q.limit} running (paused=#{q.paused})"

          {source, t} ->
            "#{t.count} #{source} events (max #{t.max_ms} ms)"
        end
      end

    "#{subject} (#{type}). Concurrent signals include " <> Enum.join(details, ", ") <> "."
  end

  defp summary(%{type: type, evidence: evidence}) do
    evidence
    |> Map.take([
      :pid,
      :name,
      :location,
      :message_queue_len,
      :growth_per_second,
      :memory_bytes,
      :used,
      :limit,
      :run_queue,
      :schedulers_online,
      :restarts_in_period,
      :intensity,
      :table,
      :size_delta,
      :waiting_callers,
      :ready,
      :waiting,
      :partition,
      :vhost,
      :consumers,
      :messages_ready,
      :messages_unacknowledged,
      :resource,
      :cycle,
      :reductions_per_second,
      :reductions_share,
      :unused_bytes
    ])
    |> Map.put(:type, type)
  end

  defp within?(event, start, stop) do
    DateTime.compare(event.timestamp, start) == :gt and
      DateTime.compare(event.timestamp, stop) != :gt
  end

  defp changes(events, key, baseline, start, now) do
    events
    |> Enum.filter(&within?(&1, baseline, now))
    |> Enum.group_by(&Map.fetch!(&1, key))
    |> Enum.flat_map(fn {name, group} ->
      {recent, previous} = Enum.split_with(group, &within?(&1, start, now))
      change(key, name, recent, previous)
    end)
    |> Enum.sort_by(&{-&1.count, &1[key]})
    |> Enum.take(5)
  end

  defp change(:exception, name, recent, previous) do
    if length(recent) > length(previous) do
      [%{exception: name, count: length(recent), previous_count: length(previous)}]
    else
      []
    end
  end

  defp change(:endpoint, name, recent, previous) do
    current = p95(recent)
    prior = p95(previous)

    if current &&
         (current >= 500 or (is_number(prior) and current >= prior * 2 and current - prior >= 100)) do
      [
        %{
          endpoint: name,
          count: length(recent),
          previous_count: length(previous),
          p95_ms: current,
          previous_p95_ms: prior
        }
      ]
    else
      []
    end
  end

  defp p95([]), do: nil

  defp p95(events) do
    events
    |> Enum.map(& &1.duration_ms)
    |> Enum.sort()
    |> Enum.at(div(length(events) * 95 - 1, 100))
  end

  defp log_counts(events, pids, start, now) do
    events
    |> Enum.filter(&(&1.pid in pids and within?(&1, start, now)))
    |> Enum.frequencies_by(&{&1.pid, &1.level})
    |> Enum.map(fn {{pid, level}, count} -> %{pid: pid, level: level, count: count} end)
    |> Enum.sort_by(& &1.count, :desc)
    |> Enum.take(5)
  end

  defp telemetry(events, start, now) do
    events
    |> Enum.filter(&within?(&1, start, now))
    |> Enum.group_by(& &1.source, & &1.duration_ms)
    |> Enum.map(fn {source, times} ->
      {source, %{count: length(times), max_ms: Enum.max(times)}}
    end)
  end

  defp queues(queues) do
    for %{queue: name, running: running, limit: limit, paused: paused} <- queues,
        is_list(running),
        is_integer(limit),
        limit > 0,
        paused or length(running) >= limit do
      %{queue: name, running: length(running), limit: limit, paused: paused}
    end
    |> Enum.take(5)
  end
end
