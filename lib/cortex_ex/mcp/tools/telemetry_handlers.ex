defmodule CortexEx.MCP.Tools.TelemetryHandlers do
  @moduledoc false
  alias CortexEx.Diagnostics.TelemetryHandlers

  @event %{
    type: "array",
    items: %{type: "string", minLength: 1, maxLength: 128},
    minItems: 1,
    maxItems: 12,
    description: "Exact event segments, e.g. [phoenix, endpoint, stop]"
  }

  def tools do
    [
      %{
        name: "telemetry_handlers",
        access: :read,
        description:
          "List Telemetry registrations grouped by exact event and function. Flags possible duplicates and missing exports without returning handler IDs or configuration.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: %{
            event: @event,
            limit: %{type: "integer", minimum: 1, maximum: 100, default: 30}
          }
        },
        callback: &list/1
      }
    ]
  end

  def event_schema, do: @event

  defp list(args) when is_map(args) do
    limit = Map.get(args, "limit", 30)

    with true <- Map.keys(args) -- ["event", "limit"] == [] and limit in 1..100,
         {:ok, event} <-
           if(Map.has_key?(args, "event"), do: event(args["event"]), else: {:ok, nil}),
         {:ok, all} <- TelemetryHandlers.inventory() do
      rows = TelemetryHandlers.select(all, event)

      TelemetryHandlers.summary(rows)
      |> Map.put(:handlers, Enum.map(Enum.take(rows, limit), &TelemetryHandlers.describe/1))
      |> Map.put(:omitted_groups, max(0, length(rows) - limit))
      |> Jason.encode()
    else
      false -> {:error, "Expected optional event and limit between 1 and 100"}
      {:error, reason} -> {:error, "Telemetry inventory: #{reason}"}
    end
  end

  defp list(_), do: {:error, "Expected an object"}

  def event(parts) when is_list(parts) and length(parts) in 1..12 do
    if Enum.all?(parts, &(is_binary(&1) and byte_size(&1) in 1..128)) do
      {:ok, Enum.map(parts, &String.to_existing_atom/1)}
    else
      {:error, "Invalid event segments"}
    end
  rescue
    ArgumentError -> {:error, "Unknown event segment"}
  end

  def event(_), do: {:error, "Expected an exact event as a non-empty array of strings"}
end
