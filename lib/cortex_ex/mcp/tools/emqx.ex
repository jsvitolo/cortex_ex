defmodule CortexEx.MCP.Tools.EMQX do
  @moduledoc false
  alias CortexEx.Diagnostics.EMQX

  def tools do
    [
      %{
        name: "emqx",
        access: :read,
        description:
          "Read cached aggregate EMQX delivery drops, session takeovers and overload signals. No client, topic or payload data.",
        inputSchema: %{type: "object", additionalProperties: false, properties: %{}},
        callback: &report/1
      }
    ]
  end

  defp report(args) when is_map(args) and map_size(args) == 0 do
    data = EMQX.snapshot()
    findings = EMQX.findings(data) |> CortexEx.Diagnostics.rank(10)
    Jason.encode(Map.put(data, :findings, findings.findings))
  end

  defp report(_), do: {:error, "Expected an empty object"}
end
