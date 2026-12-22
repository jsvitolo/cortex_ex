defmodule CortexEx.Recorder.Trends do
  @moduledoc false

  @mib 1024 * 1024
  @window 4

  def window, do: @window

  def detect(samples) when length(samples) == @window do
    first = hd(samples)
    last = List.last(samples)

    metrics = [
      {:memory_growth, :memory_bytes, 10 * @mib, 10},
      {:http_latency_growth, :http_p95_ms, 50, 25}
    ]

    global =
      for {type, key, minimum, percent} <- metrics,
          values = Enum.map(samples, & &1.metrics[key]),
          rising?(values, minimum, percent),
          do: evidence(type, key, values)

    queues = entities(samples, :top_processes, :pid, :message_queue_len, :mailbox_growth, 100, 0)
    tables = entities(samples, :ets_tables, :id, :memory_bytes, :ets_growth, @mib, 10)

    for finding <- global ++ queues ++ tables do
      Map.merge(finding, %{from_id: first.id, to_id: last.id, samples: @window})
    end
  end

  def detect(_), do: []

  # A missing measurement or a different entity breaks the sequence.
  defp entities(samples, group, identity, key, type, minimum, percent) do
    indexes = Enum.map(samples, &Map.new(&1[group], fn item -> {item[identity], item[key]} end))

    for item <- List.last(samples)[group],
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
