defmodule CortexEx.Diagnostics.Broadway do
  @moduledoc false
  alias CortexEx.{BroadwayTracker, Diagnostics}
  alias Elixir.Broadway, as: Pipeline
  @compile {:no_warn_undefined, Elixir.Broadway}

  def snapshot(broker) do
    {partial, entries} = BroadwayTracker.pipelines()
    mappings = Application.get_env(:cortex_ex, :broadway_queues, %{})

    pipelines =
      for {name, table, start} <- entries,
          row = pipeline(name, table, start, mappings, broker),
          do: row

    incomplete =
      partial or length(entries) != length(pipelines) or Enum.any?(pipelines, & &1.partial)

    %{
      status: if(incomplete, do: :partial, else: :ok),
      pipelines: Enum.sort_by(pipelines, & &1.name)
    }
  rescue
    ArgumentError -> %{status: :unavailable, pipelines: []}
  end

  defp pipeline(name, table, start, mappings, broker) do
    topology = Pipeline.topology(name)

    stages =
      for {kind, groups} <- topology, group <- Enum.take(groups, 8), reduce: [] do
        acc ->
          case kind do
            :producers ->
              [stage(:producer, nil, group.name, group.concurrency) | acc]

            :processors ->
              [stage(:processor, group.processor_key, group.name, group.concurrency) | acc]

            :batchers ->
              [
                stage(:batch_processor, group.batcher_key, group.name, group.concurrency),
                stage(:batcher, group.batcher_key, group.batcher_name, 1) | acc
              ]
          end
      end

    queue = if is_map(mappings) and is_binary(mappings[name]), do: mappings[name]
    observed = if queue, do: Enum.find(broker[:queues] || [], &(&1.name == queue))

    %{
      name: inspect(name),
      topology: Enum.reverse(stages),
      metrics: BroadwayTracker.metrics(table, start),
      partial:
        Enum.any?(topology, fn {_, groups} -> length(groups) > 8 end) or
          Enum.any?(stages, &(&1.observed < &1.concurrency)),
      queue: queue,
      rabbitmq:
        observed &&
          Map.take(observed, [
            :name,
            :vhost,
            :messages_ready,
            :messages_unacknowledged,
            :consumers,
            :publish_rate,
            :deliver_rate,
            :ack_rate
          ])
    }
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp stage(kind, key, name, concurrency) do
    infos =
      for i <- 0..(min(concurrency, 32) - 1),
          is_atom(name),
          registered = registered(kind, name, i),
          pid = Process.whereis(registered),
          info = Process.info(pid, [:memory, :message_queue_len]),
          do: info

    %{
      stage: kind,
      key: key,
      concurrency: concurrency,
      observed: length(infos),
      memory_bytes: if(infos != [], do: Enum.sum(Enum.map(infos, & &1[:memory]))),
      max_mailbox: Enum.max(Enum.map(infos, & &1[:message_queue_len]), fn -> nil end)
    }
  end

  defp registered(:batcher, name, _), do: name

  defp registered(_, name, index) do
    String.to_existing_atom(Atom.to_string(name) <> "_" <> Integer.to_string(index))
  rescue
    ArgumentError -> nil
  end

  def findings(data), do: Enum.flat_map(data.pipelines, &pipeline_findings/1)

  defp pipeline_findings(p) do
    base = %{
      name: p.name,
      queue: p.queue,
      messages_ready: p.rabbitmq && p.rabbitmq.messages_ready
    }

    failures =
      if p.metrics.failed > 0 do
        [
          Diagnostics.finding(
            :broadway_failures,
            false,
            Map.merge(base, Map.take(p.metrics, [:successful, :failed])),
            "Check handle_failed and retry policies for this pipeline.",
            p.metrics.failed
          )
        ]
      else
        []
      end

    latency =
      for s <- p.metrics.stages, s.latency_samples >= 5, s.p95_ms >= 500 do
        Diagnostics.finding(
          :broadway_latency,
          false,
          Map.merge(base, s),
          "Compare processor and batch callback times with downstream requests and queue history.",
          s.p95_ms / 500
        )
      end

    pressure =
      for s <- p.topology, is_integer(s.max_mailbox), s.max_mailbox >= 100 do
        Diagnostics.finding(
          :broadway_mailbox,
          false,
          Map.merge(base, s),
          "Check stage demand, concurrency and downstream latency.",
          s.max_mailbox / 100
        )
      end

    backlog =
      for %{messages_ready: ready, publish_rate: rate} <- [p.rabbitmq],
          is_integer(ready) and ready > 0,
          is_number(rate) and rate > p.metrics.messages_per_second and
            p.metrics.window_seconds >= 10 do
        Diagnostics.finding(
          :broadway_queue_pressure,
          false,
          Map.merge(base, %{
            publish_rate: rate,
            local_completion_rate: p.metrics.messages_per_second
          }),
          "Compare all consumers and broker delivery rates. This pipeline only measures the local node.",
          1
        )
      end

    failures ++ latency ++ pressure ++ backlog
  end

  def summary(data) do
    %{
      data
      | pipelines:
          Enum.map(data.pipelines, fn p ->
            %{
              name: p.name,
              queue: p.queue,
              partial: p.partial,
              metrics: p.metrics,
              max_mailbox:
                p.topology
                |> Enum.map(& &1.max_mailbox)
                |> Enum.reject(&is_nil/1)
                |> Enum.max(fn -> nil end)
            }
          end)
    }
  end
end
