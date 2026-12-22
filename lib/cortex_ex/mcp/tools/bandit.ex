defmodule CortexEx.MCP.Tools.Bandit do
  @moduledoc false
  alias CortexEx.Diagnostics.{HTTPServer, PhoenixHealth}

  def tools do
    [
      %{
        name: "bandit",
        access: :read,
        description:
          "Inspect local Thousand Island listeners, per-acceptor capacity, sampled sockets, recent tracked requests and possible Phoenix route shadows. window_ms looks back without attaching handlers.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: %{
            window_ms: %{type: "integer", minimum: 1, maximum: 300_000, default: 60_000}
          }
        },
        callback: &report/1
      }
    ]
  end

  defp report(args) when is_map(args) do
    window = Map.get(args, "window_ms", 60_000)

    if Map.keys(args) -- ["window_ms"] == [] and window in 1..300_000 do
      now = DateTime.utc_now()

      Jason.encode(%{
        server: HTTPServer.snapshot(),
        phoenix: HTTPServer.bounded(&PhoenixHealth.routers/0),
        window_ms: window,
        requests: PhoenixHealth.requests(DateTime.add(now, -window, :millisecond), now)
      })
    else
      {:error, "Expected only window_ms between 1 and 300000"}
    end
  end

  defp report(_), do: {:error, "Expected an object"}
end
