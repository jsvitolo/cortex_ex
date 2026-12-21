defmodule CortexEx.MCP.Tools.Diagnose do
  @moduledoc false
  alias CortexEx.Diagnostics

  def tools do
    [
      %{
        name: "diagnose",
        access: :read,
        description: """
        Check the local BEAM for resource pressure, scheduler backlog, long mailboxes
        and large processes. Returns ranked findings, evidence and next steps.
        By default compare two samples 250 ms apart. No tracing or message contents.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: %{
            quick: %{type: "boolean", default: false, description: "Take a single sample."},
            limit: %{
              type: "integer",
              minimum: 1,
              maximum: 50,
              default: 10,
              description: "Maximum findings to return."
            }
          }
        },
        callback: &diagnose/1
      }
    ]
  end

  def diagnose(args) when is_map(args) do
    quick = Map.get(args, "quick", false)
    limit = Map.get(args, "limit", 10)

    cond do
      Map.keys(args) -- ["quick", "limit"] != [] -> {:error, "Expected only quick and limit"}
      not is_boolean(quick) -> {:error, "quick must be a boolean"}
      limit not in 1..50 -> {:error, "limit must be an integer from 1 to 50"}
      true -> Jason.encode(Diagnostics.run(quick, limit))
    end
  end

  def diagnose(_), do: {:error, "Expected an object"}
end
