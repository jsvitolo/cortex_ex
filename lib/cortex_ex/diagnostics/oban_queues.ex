defmodule CortexEx.Diagnostics.ObanQueues do
  @moduledoc false
  alias CortexEx.{Recorder, TelemetryOperations, TelemetryTracker}

  @max_queues 32
  @producers [{{{:"$1", {:producer, :"$2"}}, :"$3", :_}, [], [{{:"$1", :"$2", :"$3"}}]}]

  def instance(name) when is_atom(name) and not is_nil(name), do: inspect(name)
  def instance(name) when is_binary(name) and byte_size(name) in 1..128, do: inspect(name)
  def instance(_), do: nil

  def run(args) when is_map(args) do
    seconds = Map.get(args, "window_seconds", 60)
    limit = Map.get(args, "limit", 10)
    server = Map.get(args, "server", false)

    with true <- Map.keys(args) -- ~w(instance queue window_seconds limit server) == [],
         true <- seconds in 1..3600 and limit in 1..50 and is_boolean(server),
         true <-
           Enum.all?(~w(instance queue), fn key ->
             not Map.has_key?(args, key) or valid?(args[key])
           end),
         true <- not server or (is_binary(args["instance"]) and is_binary(args["queue"])) do
      scan = local(args["instance"], args["queue"])

      case scan.queues do
        [] ->
          {:error, "No matching local Oban producer"}

        [_, _ | _] when server ->
          {:error, "Select exactly one Oban instance and queue"}

        queues ->
          {events, capped, attached} = events(seconds)
          history = history()

          rows =
            for q <- queues do
              key = {q.instance, q.queue}
              group = Map.get(events, key, [])

              row =
                summary(q, history)
                |> Map.put(:configured_limit, configured_limit(q))
                |> Map.merge(workers(group, limit))

              if server, do: Map.put(row, :server, backlog(q)), else: row
            end

          Jason.encode(
            Map.merge(scan, %{
              queues: rows,
              window_seconds: seconds,
              buffer_capped: capped,
              telemetry_attached: attached
            })
          )
      end
    else
      _ -> {:error, "Invalid Oban options. server=true requires an exact instance and queue."}
    end
  end

  def run(_), do: {:error, "Expected an object"}

  defp valid?(s),
    do: is_binary(s) and byte_size(s) in 1..256 and String.valid?(s) and String.printable?(s)

  def local(selected \\ nil, queue \\ nil) do
    producers =
      if Process.whereis(Oban.Registry), do: Registry.select(Oban.Registry, @producers), else: []

    targets =
      for {name, q, pid} <- producers,
          label = instance(name),
          valid?(q),
          is_nil(selected) or label == selected,
          is_nil(queue) or queue == q,
          do: {label, q, pid, name}

    selected = Enum.sort(targets) |> Enum.take(@max_queues)

    results =
      Task.async_stream(selected, &check/1,
        max_concurrency: @max_queues,
        timeout: 100,
        on_timeout: :kill_task
      )

    rows =
      for {{label, q, pid, name}, result} <- Enum.zip(selected, results) do
        base = %{instance: label, queue: q, producer: pid, name: name, status: :unavailable}

        case result do
          {:ok, %{} = stats} -> Map.merge(base, stats)
          _ -> base
        end
      end

    %{queues: rows, omitted: length(targets) - length(rows)}
  rescue
    ArgumentError -> %{queues: [], omitted: 0}
  end

  defp check({_, q, pid, name}) do
    with %{running: ids, paused: paused, limit: limit}
         when is_list(ids) and is_boolean(paused) and is_integer(limit) and limit > 0 <-
           apply(Oban, :check_queue, [name, [queue: q]]),
         ^pid <- apply(Oban.Registry, :whereis, [name, {:producer, q}]) do
      count = length(ids)

      status =
        cond do
          paused -> :paused
          count >= limit -> :saturated
          count == 0 -> :idle
          true -> :busy
        end

      %{
        status: status,
        paused: paused,
        limit: limit,
        running: count,
        occupancy: count / limit,
        ids:
          if(count in 1..1000 and not paused and Enum.all?(ids, &is_integer/1),
            do: Enum.sort(ids)
          )
      }
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # Keep the exact running set only in private recorder state. Missing samples,
  # pauses, producer restarts and job turnover break the observation.
  def capture(previous) do
    scan = local()
    now = System.monotonic_time(:millisecond)

    next =
      for %{ids: [_ | _] = ids, producer: pid} <- scan.queues, into: %{} do
        progress =
          case previous[pid] do
            %{ids: ^ids} = old -> %{old | samples: old.samples + 1, last: now}
            _ -> %{ids: ids, samples: 1, first: now, last: now}
          end

        {pid, progress}
      end

    {%{scan | queues: Enum.map(scan.queues, &summary(&1, next))}, next}
  end

  defp summary(q, history) do
    progress =
      case history[q.producer] do
        %{ids: ids} = h when ids == q.ids ->
          %{
            unchanged_samples: h.samples,
            observed_ms: h.last - h.first,
            no_progress_observed: h.samples >= 4
          }

        _ ->
          nil
      end

    q |> Map.drop([:name, :ids, :producer]) |> Map.put(:progress, progress)
  end

  defp history do
    GenServer.call(Recorder, :oban_progress, 150)
  catch
    :exit, _ -> %{}
  end

  defp events(seconds) do
    {events, capped, attached} = GenServer.call(TelemetryTracker, {:oban_sample, seconds}, 150)
    {Enum.group_by(events, &{&1.metadata.instance, &1.metadata.queue}), capped, attached}
  catch
    :exit, _ -> {%{}, false, false}
  end

  defp workers(events, limit) do
    rows =
      events
      |> Enum.group_by(& &1.metadata.worker)
      |> Enum.map(fn {worker, group} ->
        stats = TelemetryOperations.stats(Enum.map(group, & &1.operation))

        Map.merge(stats, %{worker: worker, retry_attempts: Enum.count(group, & &1.metadata.retry)})
      end)
      |> Enum.sort_by(& &1.p95_ms, :desc)

    %{
      timed_attempts: length(events),
      workers: Enum.take(rows, limit),
      omitted_workers: max(0, length(rows) - limit)
    }
  end

  defp configured_limit(q) do
    conf = apply(Oban, :config, [q.name])

    Enum.find_value(conf.queues, fn {name, options} ->
      if to_string(name) == q.queue do
        limit = if is_list(options), do: options[:limit], else: options
        if is_integer(limit), do: limit
      end
    end)
  rescue
    _ -> nil
  end

  defp backlog(q) do
    conf = apply(Oban, :config, [q.name])
    apply(CortexEx.Diagnostics.ObanBacklog, :read, [conf, q.queue])
  rescue
    _ -> %{status: :unavailable}
  catch
    :exit, _ -> %{status: :unavailable}
  end
end
