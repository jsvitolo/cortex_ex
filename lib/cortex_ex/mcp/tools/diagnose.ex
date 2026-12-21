defmodule CortexEx.MCP.Tools.Diagnose do
  @moduledoc false
  alias CortexEx.Diagnostics

  def tools do
    [
      %{
        name: "diagnose",
        access: :read,
        description: """
        Check the local BEAM for resource pressure, scheduler backlog, long mailboxes,
        large processes and ETS tables, supervisor restart loops, callers blocked on
        one process, call deadlocks, allocator fragmentation and busy processes.
        Returns ranked findings, evidence and next steps.
        Correlates findings with recent HTTP latency, errors, slow telemetry events,
        matching process logs and local Oban queue activity when available.
        Temporal overlap alone does not establish causation.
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
      true -> run_exclusive(quick, limit)
    end
  end

  def diagnose(_), do: {:error, "Expected an object"}

  # Only one diagnose runs per node at a time; concurrent calls fail fast
  # instead of queuing more full process scans.
  defp run_exclusive(quick, limit) do
    case :global.trans({__MODULE__, self()}, fn -> run(quick, limit) end, [node()], 0) do
      :aborted -> {:error, "diagnose is already running; try again shortly"}
      result -> result
    end
  end

  defp run(quick, limit) do
    {:ok, Jason.encode!(Diagnostics.run(quick, limit))}
  rescue
    e -> {:error, "diagnose failed: #{Exception.message(e)}"}
  end
end
