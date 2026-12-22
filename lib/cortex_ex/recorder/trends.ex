defmodule CortexEx.Recorder.Trends do
  @moduledoc false

  @mib 1024 * 1024
  @window 4

  def window, do: @window

  def detect(samples) when length(samples) == @window do
    first = hd(samples)
    last = List.last(samples)

    metrics = [
      {:telemetry_handler_growth, :telemetry_registrations, 3, 0},
      {:memory_growth, :memory_bytes, 10 * @mib, 10},
      {:binary_growth, :binary_bytes, 10 * @mib, 10},
      {:rss_gap_growth, :rss_minus_beam_bytes, 32 * @mib, 10},
      {:http_latency_growth, :http_p95_ms, 50, 25}
    ]

    global =
      for {type, key, minimum, percent} <- metrics,
          values = Enum.map(samples, & &1.metrics[key]),
          rising?(values, minimum, percent),
          type != :rss_gap_growth or hd(values) >= 0,
          do: evidence(type, key, values)

    queues = entities(samples, :top_processes, :pid, :message_queue_len, :mailbox_growth, 100, 0)
    tables = entities(samples, :ets_tables, :id, :memory_bytes, :ets_growth, @mib, 10)

    heaps = entities(samples, :top_heaps, :pid, :heap_bytes, :heap_growth, @mib, 10)

    for finding <- global ++ queues ++ tables ++ heaps ++ pool_trends(samples) do
      Map.merge(finding, %{from_id: first.id, to_id: last.id, samples: @window})
    end
  end

  def detect(_), do: []

  # A missing measurement or a different entity breaks the sequence.
  defp entities(samples, group, identity, key, type, minimum, percent) do
    indexes =
      Enum.map(
        samples,
        &Map.new(Map.get(&1, group, []), fn item -> {item[identity], item[key]} end)
      )

    for item <- Map.get(List.last(samples), group, []),
        values = Enum.map(indexes, & &1[item[identity]]),
        rising?(values, minimum, percent) do
      Map.merge(evidence(type, key, values), Map.take(item, [identity, :name]))
    end
  end

  defp rising?([first | _] = values, minimum, percent) do
    Enum.all?(values, &is_number/1) and
      Enum.all?(Enum.zip(values, tl(values)), fn {a, b} -> b > a end) and
      List.last(values) - first >= max(minimum, first * percent / 100)
  end

  defp evidence(type, metric, values) do
    %{type: type, metric: metric, values: values, delta: List.last(values) - hd(values)}
  end

  # A restarted partition has a new pool PID. Missing or unavailable metrics
  # must break the series rather than being interpreted as zero waiting.
  defp pools(sample) do
    for %{pid: pid, ready: _, waiting: _} = pool <- sample.postgrex.pools,
        into: %{},
        do: {pid, pool}
  end

  defp pool_trends(samples) do
    indexes = Enum.map(samples, &pools/1)

    for {pid, pool} <- List.last(indexes),
        series = Enum.map(indexes, & &1[pid]),
        Enum.all?(series),
        values = Enum.map(series, & &1.waiting),
        {type, true} <- [
          pool_saturation: Enum.all?(series, &(&1.ready == 0 and &1.waiting > 0)),
          pool_queue_growth: rising?(values, 3, 0)
        ] do
      evidence(type, :waiting, values)
      |> Map.merge(Map.take(pool, [:name, :partition, :pid]))
      |> Map.put(:observed_ms, DateTime.diff(List.last(samples).at, hd(samples).at, :millisecond))
    end
  end

  def pool_deltas(first, last) do
    previous = pools(first)

    for {pid, pool} <- pools(last), old = previous[pid] do
      Map.merge(Map.take(pool, [:name, :partition, :pid]), %{
        ready_delta: pool.ready - old.ready,
        waiting_delta: pool.waiting - old.waiting
      })
    end
  end

  def table_deltas(first, last) do
    previous = Map.new(first.ets_tables, &{&1.id, &1})

    for table <- last.ets_tables, old = previous[table.id] do
      %{
        id: table.id,
        name: table.name,
        size_delta: table.size - old.size,
        memory_bytes_delta: table.memory_bytes - old.memory_bytes
      }
    end
    |> Enum.sort_by(& &1.memory_bytes_delta, :desc)
  end
end
