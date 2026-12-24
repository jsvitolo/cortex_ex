defmodule CortexEx.MCP.Tools.Postgrex do
  @moduledoc false

  alias CortexEx.Diagnostics.Postgrex

  def tools do
    if Code.ensure_loaded?(Ecto.Adapters.SQL) or Code.ensure_loaded?(Elixir.Postgrex) do
      [
        %{
          name: "postgrex",
          access: :read,
          description: """
          Show local Ecto and standalone Postgrex pools, ready connections and checkout queues.
          Map direct Postgrex backend PIDs to local checkout owner PIDs when available.
          Show checkout waiters, elapsed wait and source locations for callers and owners when available.
          With read_data and server=true, run a fixed read-only query for transactions and lock blockers
          across the selected database and role. No SQL text or connection settings returned.
          """,
          inputSchema: %{
            type: "object",
            additionalProperties: false,
            properties: %{
              repo: %{
                type: "string",
                description: "Exact running repo or standalone pool name from pools[].name"
              },
              server: %{
                type: "boolean",
                default: false,
                description:
                  "Query one repo or standalone pool for PostgreSQL activity (requires read_data)"
              }
            }
          },
          callback: &postgrex/1
        }
      ]
    else
      []
    end
  end

  def postgrex(args) when is_map(args) do
    server = Map.get(args, "server", false)

    cond do
      Map.keys(args) -- ["repo", "server"] != [] ->
        {:error, "Expected only repo and server"}

      not is_boolean(server) ->
        {:error, "server must be a boolean"}

      Map.has_key?(args, "repo") and not is_binary(args["repo"]) ->
        {:error, "repo must be a string"}

      true ->
        with {:ok, result} <- Postgrex.report(args["repo"], server), do: Jason.encode(result)
    end
  end

  def postgrex(_), do: {:error, "Expected an object"}
end
