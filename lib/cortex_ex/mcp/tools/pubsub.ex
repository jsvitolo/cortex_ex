defmodule CortexEx.MCP.Tools.PubSub do
  @moduledoc false
  alias CortexEx.Diagnostics.PubSub

  def tools do
    if pubsub_available?() do
      [
        %{
          name: "pubsub_diagnose",
          access: :read,
          description:
            "Compare local subscriber mailboxes by anonymized topic. Broadcast counts require CortexEx.PubSub.note_broadcast/2. A queue can contain unrelated messages.",
          inputSchema: %{
            type: "object",
            additionalProperties: false,
            properties: %{
              pubsub: %{type: "string", description: "Exact local server name"},
              limit: %{type: "integer", minimum: 1, maximum: 50, default: 20},
              sample_ms: %{type: "integer", minimum: 50, maximum: 1000, default: 250},
              window_seconds: %{type: "integer", minimum: 1, maximum: 3600, default: 60}
            }
          },
          callback: &PubSub.run/1
        },
        %{
          name: "pubsub_topology",
          access: :read_data,
          description: """
          Lists Phoenix.PubSub topics with their subscribers.
          Each entry includes: topic, pubsub (server name), subscriber_count, and subscribers (pids).
          Only available when Phoenix.PubSub is loaded.
          """,
          inputSchema: %{
            type: "object",
            properties: %{
              pubsub: %{
                type: "string",
                description:
                  "Optional: filter to a specific PubSub server name (e.g. 'MyApp.PubSub')"
              }
            }
          },
          callback: &pubsub_topology/1
        }
      ]
    else
      []
    end
  end

  # ── pubsub_topology ───────────────────────────────────────────

  def pubsub_topology(args) do
    if not pubsub_available?() do
      {:error, "Phoenix.PubSub is not available in this application"}
    else
      result =
        PubSub.servers(Map.get(args, "pubsub"))
        |> Enum.flat_map(&extract_topics/1)
        |> Enum.sort_by(& &1.topic)

      {:ok, Jason.encode!(result, pretty: true)}
    end
  rescue
    e -> {:error, "pubsub_topology failed: #{Exception.message(e)}"}
  end

  # ── Helpers ───────────────────────────────────────────────────

  defp pubsub_available? do
    Code.ensure_loaded?(Phoenix.PubSub)
  end

  defp extract_topics(pubsub_name) do
    try do
      PubSub.entries(pubsub_name)
      |> Enum.group_by(fn {topic, _pid} -> topic end, fn {_topic, pid} -> pid end)
      |> Enum.map(fn {topic, pids} ->
        uniq_pids = Enum.uniq(pids)

        %{
          topic: to_string(topic),
          pubsub: PubSub.label(pubsub_name),
          subscriber_count: length(uniq_pids),
          subscribers: Enum.map(uniq_pids, &inspect/1)
        }
      end)
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end
end
