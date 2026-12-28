defmodule CortexEx.MCP.Tools.Routes do
  @moduledoc false

  alias CortexEx.MCP.ProjectModules

  def tools do
    [
      %{
        name: "routes",
        access: :read,
        description: """
        Lists all Phoenix routes with HTTP method, path, controller/live_view, action, and pipe_through pipelines.
        Equivalent to `mix phx.routes` but as a structured MCP tool.
        From an umbrella root, covers every local app, started or not.
        """,
        inputSchema: %{type: "object", properties: %{}},
        callback: &get_routes/1
      }
    ]
  end

  def get_routes(_args) do
    routers = find_routers()

    routes =
      Enum.flat_map(routers, fn router ->
        if function_exported?(router, :__routes__, 0) do
          router.__routes__()
          |> Enum.map(fn route ->
            %{
              method: route.verb |> to_string() |> String.upcase(),
              path: route.path,
              plug: inspect(route.plug),
              plug_opts: inspect(route.plug_opts),
              pipe_through: Map.get(route, :pipe_through, []) |> Enum.map(&to_string/1)
            }
          end)
        else
          []
        end
      end)

    case routes do
      [] -> {:error, "No Phoenix routes found"}
      _ -> {:ok, Jason.encode!(routes, pretty: true)}
    end
  rescue
    e -> {:error, "routes failed: #{Exception.message(e)}"}
  end

  defp find_routers do
    for app <- ProjectModules.apps(),
        mod <- ProjectModules.modules(app),
        ProjectModules.exports?(mod, :__routes__, 0),
        Code.ensure_loaded?(mod),
        do: mod
  end
end
