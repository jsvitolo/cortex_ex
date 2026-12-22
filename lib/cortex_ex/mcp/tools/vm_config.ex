defmodule CortexEx.MCP.Tools.VMConfig do
  @moduledoc false

  def tools do
    [
      %{
        name: "vm_config",
        access: :read,
        description: """
        Compare online schedulers, busy-wait startup flags and VM limits with visible
        Linux cgroup CPU quotas, throttled periods, memory usage and OOM kills.
        Samples counters about 250 ms apart when available. No runtime changes.
        """,
        inputSchema: %{type: "object", properties: %{}, additionalProperties: false},
        callback: &run/1
      }
    ]
  end

  defp run(args) when is_map(args) and map_size(args) == 0 do
    Jason.encode(CortexEx.Diagnostics.VMConfig.inspect_vm())
  end

  defp run(_), do: {:error, "vm_config accepts an empty object"}
end
