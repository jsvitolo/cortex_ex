defmodule CortexEx.Recorder.QueueHistory do
  @moduledoc false

  def deltas(first, last) do
    previous = Map.new(get_in(first, [:rabbitmq, :queues]) || [], &{{&1.vhost, &1.name}, &1})

    for queue <- get_in(last, [:rabbitmq, :queues]) || [],
        old = previous[{queue.vhost, queue.name}] do
      changes =
        for key <- [:consumers, :messages, :messages_ready, :messages_unacknowledged, :memory],
            is_integer(queue[key]) and is_integer(old[key]),
            into: %{},
            do: {key, queue[key] - old[key]}

      %{name: queue.name, vhost: queue.vhost, delta: changes}
    end
    |> Enum.sort_by(&(&1.delta[:messages_ready] || 0), :desc)
  end

  def filter(history, name) do
    samples =
      for sample <- history.samples do
        broker = sample[:rabbitmq] || %{status: :disabled}
        queue = Enum.find(broker[:queues] || [], &(&1.name == name))

        %{
          id: sample.id,
          at: sample.at,
          http_p95_ms: sample.metrics.http_p95_ms,
          rabbitmq: CortexEx.Diagnostics.RabbitMQ.summary(broker),
          broadway:
            Enum.filter(get_in(sample, [:broadway, :pipelines]) || [], &(&1.queue == name)),
          queue: queue
        }
      end

    trend =
      if history.trend do
        history.trend
        |> Map.take([:from_id, :to_id, :from, :to, :rabbitmq_deltas])
        |> Map.update!(:rabbitmq_deltas, &Enum.filter(&1, fn row -> row.name == name end))
      end

    %{history | samples: samples, trend: trend}
  end
end
