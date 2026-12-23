defmodule CortexEx.MCP.Tools.Broadway do
  @moduledoc false
  alias CortexEx.Diagnostics.{Broadway, RabbitMQ}

  def tools do
    for {name, description} <- [
          {"broadway",
           "List local Broadway pipelines, stage concurrency, observed memory and mailbox pressure."},
          {"broadway_metrics",
           "Recent terminal message outcomes, throughput and sampled processor and batch latencies by pipeline."},
          {"broadway_diagnose",
           "Check Broadway failures, slow processing, stage mailboxes and configured RabbitMQ queue pressure."}
        ] do
      %{
        name: name,
        description: description,
        access: :read,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: %{
            pipeline: %{
              type: "string",
              minLength: 1,
              description: "Exact pipeline name from broadway"
            }
          }
        },
        callback: &call(name, &1)
      }
    end
  end

  defp call(name, args) when is_map(args) do
    filter = args["pipeline"]

    if Map.keys(args) -- ["pipeline"] == [] and
         (not Map.has_key?(args, "pipeline") or (is_binary(filter) and String.trim(filter) != "")) do
      data = Broadway.snapshot(RabbitMQ.snapshot())

      data =
        if filter,
          do: %{data | pipelines: Enum.filter(data.pipelines, &(&1.name == filter))},
          else: data

      result =
        case name do
          "broadway" ->
            %{data | pipelines: Enum.map(data.pipelines, &Map.delete(&1, :metrics))}

          "broadway_metrics" ->
            %{data | pipelines: Enum.map(data.pipelines, &Map.delete(&1, :topology))}

          "broadway_diagnose" ->
            findings =
              data
              |> Broadway.findings()
              |> Enum.sort_by(&elem(&1, 0), :desc)
              |> Enum.map(&elem(&1, 1))

            Map.merge(data, %{finding_count: length(findings), findings: Enum.take(findings, 50)})
        end

      Jason.encode(result)
    else
      {:error, "Expected only an optional exact pipeline name"}
    end
  end

  defp call(_, _), do: {:error, "Expected an object"}
end
