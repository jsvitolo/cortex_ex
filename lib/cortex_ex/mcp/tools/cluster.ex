defmodule CortexEx.MCP.Tools.Cluster do
  @moduledoc false
  alias CortexEx.Cluster

  def tools do
    [
      %{
        name: "cluster",
        access: :read,
        description: """
        Compare local and authorized connected nodes. Returns bounded VM snapshots,
        distribution counters, recent Flight Recorder summaries and connectivity differences.
        diagnose adds quick finding summaries. Remote reads require a verified member
        on both nodes. Missing responses do not prove a partition.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: %{
            action: %{type: "string", enum: ~w(compare snapshot diagnose), default: "compare"},
            nodes: %{
              type: "array",
              minItems: 1,
              maxItems: 8,
              uniqueItems: true,
              items: %{type: "string", minLength: 1, maxLength: 255}
            },
            timeout_ms: %{type: "integer", minimum: 100, maximum: 3000, default: 1500}
          }
        },
        callback: &run/2
      }
    ]
  end

  defp run(args, identity) when is_map(args) do
    action = Map.get(args, "action", "compare")
    timeout = Map.get(args, "timeout_ms", 1500)
    allowed = Cluster.names()
    targets = Map.get(args, "nodes", Enum.take(allowed, 8))

    cond do
      Map.keys(args) -- ~w(action nodes timeout_ms) != [] ->
        {:error, "Unexpected cluster argument"}

      action not in ~w(compare snapshot diagnose) ->
        {:error, "Expected compare, snapshot or diagnose"}

      timeout not in 100..3000 ->
        {:error, "timeout_ms must be 100 to 3000"}

      not is_list(targets) or length(targets) not in 1..8 or Enum.uniq(targets) != targets or
          not Enum.all?(targets, &(&1 in allowed)) ->
        {:error, "Expected 1 to 8 distinct authorized node names"}

      true ->
        omitted = if Map.has_key?(args, "nodes"), do: 0, else: length(allowed) - length(targets)
        result = Cluster.collect(targets, action, timeout, identity)

        Jason.encode(
          Map.merge(result, %{omitted_nodes: omitted, partial: result.partial or omitted > 0})
        )
    end
  end

  defp run(_, _), do: {:error, "Expected an object"}
end
