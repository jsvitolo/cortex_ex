defmodule CortexEx.MCP.Tools.RabbitMQ do
  @moduledoc false
  alias CortexEx.Diagnostics.RabbitMQ

  def tools do
    for {name, description} <- [
          {"rabbitmq_queues",
           "List queue depths, consumers, memory and rates from the configured RabbitMQ vhost. Up to 100 queues."},
          {"rabbitmq_diagnose",
           "Check broker resource alarms, missing consumers, outstanding acknowledgements, backlog, dead letters and redeliveries."}
        ] do
      %{
        name: name,
        description: description,
        access: :read,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: %{
            queue: %{
              type: "string",
              minLength: 1,
              maxLength: 255,
              description: "Exact queue name within the sampled vhost"
            }
          }
        },
        callback: &call(name, &1)
      }
    end
  end

  defp call(name, args) when is_map(args) do
    queue = args["queue"]

    if Map.keys(args) -- ["queue"] == [] and
         (not Map.has_key?(args, "queue") or valid_queue?(queue)) do
      data = RabbitMQ.snapshot()

      selected =
        if queue && data[:queues],
          do: Map.update!(data, :queues, &Enum.filter(&1, fn q -> q.name == queue end)),
          else: data

      case {name, selected} do
        {"rabbitmq_diagnose", %{queues: _}} ->
          findings =
            selected
            |> RabbitMQ.findings()
            |> Enum.sort_by(fn {score, f} -> {f.severity == :critical, score} end, :desc)
            |> Enum.map(&elem(&1, 1))

          selected
          |> RabbitMQ.summary()
          |> Map.merge(%{
            checked: length(selected.queues),
            finding_count: length(findings),
            findings: Enum.take(findings, 50)
          })
          |> Jason.encode()

        _ ->
          Jason.encode(selected)
      end
    else
      {:error, "Expected only an optional exact queue name"}
    end
  end

  defp call(_, _), do: {:error, "Expected an object"}

  def valid_queue?(name), do: is_binary(name) and byte_size(name) in 1..255
end
