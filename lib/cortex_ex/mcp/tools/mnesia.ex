defmodule CortexEx.MCP.Tools.Mnesia do
  @moduledoc false
  alias CortexEx.Diagnostics.Mnesia

  def tools do
    [
      %{
        name: "mnesia",
        access: :read,
        description:
          "Inspect local Mnesia lock waits, blocker PIDs, cumulative transaction counters and replica availability without table names, keys or records.",
        inputSchema: %{type: "object", additionalProperties: false, properties: %{}},
        callback: &report/1
      }
    ]
  end

  defp report(args) when is_map(args) and map_size(args) == 0, do: Jason.encode(Mnesia.snapshot())
  defp report(_), do: {:error, "Expected an empty object"}
end
