defmodule CortexEx.MCP.Tools.Ranch do
  @moduledoc false
  alias CortexEx.Diagnostics.Ranch

  def tools do
    for adapter <- [:ranch, :cowboy] do
      %{
        name: Atom.to_string(adapter),
        access: :read,
        description:
          "Inspect local #{adapter} listeners, acceptors and per-supervisor connection pressure. Cowboy request counts require CortexEx.CowboyStream.",
        inputSchema: %{type: "object", properties: %{}, additionalProperties: false},
        callback: &report(adapter, &1)
      }
    end
  end

  defp report(adapter, args) when is_map(args) and map_size(args) == 0,
    do: Jason.encode(Ranch.snapshot(adapter))

  defp report(_, _), do: {:error, "Expected an empty object"}
end
