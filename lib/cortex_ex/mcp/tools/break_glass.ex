defmodule CortexEx.MCP.Tools.BreakGlass do
  @moduledoc false
  def tools do
    [
      %{
        name: "break_glass",
        access: :admin,
        description:
          "Identified admins only. Grant one existing member read_data or intrusive access for 1–60 minutes with incident and reason, revoke by grant_id, or list active grants and the latest 50 events with timeline.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          required: ["action"],
          properties: %{
            action: %{type: "string", enum: ~w(grant revoke timeline)},
            email: %{type: "string"},
            permission: %{type: "string", enum: ~w(read_data intrusive)},
            incident: %{type: "string", minLength: 1, maxLength: 64},
            reason: %{type: "string", minLength: 1, maxLength: 256},
            ttl_minutes: %{type: "integer", minimum: 1, maximum: 60},
            grant_id: %{type: "integer", minimum: 1}
          }
        },
        callback: &call/2
      }
    ]
  end

  defp call(args, %CortexEx.Identity{email: actor}) do
    case CortexEx.BreakGlass.manage(actor, args) do
      {:ok, result} -> Jason.encode(result)
      {:error, reason} -> {:error, "Break glass: #{reason}"}
    end
  end

  defp call(_, _), do: {:error, "A verified admin identity is required"}
end
