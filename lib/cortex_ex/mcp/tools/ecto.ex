defmodule CortexEx.MCP.Tools.Ecto do
  @moduledoc false

  alias CortexEx.MCP.ProjectModules

  def tools do
    if ecto_available?() do
      [
        %{
          name: "ecto_diagnose",
          access: :read_data,
          description:
            "Group Ecto SQL fingerprints by completed request and repo. Flag possible N+1 reads and compare execution with pool wait. Use the internal id from get_recent_requests.",
          inputSchema: %{
            type: "object",
            additionalProperties: false,
            properties: %{
              request_id: %{
                type: "string",
                description: "Internal id from get_recent_requests, not the HTTP header"
              },
              window_seconds: %{type: "integer", minimum: 1, maximum: 3600, default: 60},
              min_repetitions: %{type: "integer", minimum: 2, maximum: 100, default: 3},
              limit: %{type: "integer", minimum: 1, maximum: 100, default: 20}
            }
          },
          callback: &CortexEx.Diagnostics.EctoQueries.run/1
        },
        %{
          name: "ecto_schemas",
          access: :read,
          description: """
          Lists all Ecto schema modules with their fields, types, and associations.
          Returns detailed schema information including field types, primary keys,
          associations (has_many, belongs_to, has_one), and source table name.
          From an umbrella root, covers every local app, started or not.
          """,
          inputSchema: %{type: "object", properties: %{}},
          callback: &ecto_schemas/1
        }
      ]
    else
      []
    end
  end

  def ecto_schemas(_args) do
    schemas =
      for app <- ProjectModules.apps(),
          module <- ProjectModules.modules(app),
          ProjectModules.exports?(module, :__schema__, 1),
          Code.ensure_loaded?(module),
          do: schema_info(module)

    case schemas do
      [] -> {:error, "No Ecto schemas found"}
      _ -> {:ok, Jason.encode!(schemas, pretty: true)}
    end
  rescue
    e -> {:error, "ecto_schemas failed: #{Exception.message(e)}"}
  end

  defp schema_info(module) do
    fields =
      module.__schema__(:fields)
      |> Enum.map(fn field ->
        %{name: field, type: inspect(module.__schema__(:type, field))}
      end)

    associations =
      module.__schema__(:associations)
      |> Enum.map(fn assoc ->
        info = module.__schema__(:association, assoc)

        %{
          name: assoc,
          type: assoc_type(info),
          related: inspect(related(info))
        }
      end)

    %{
      module: inspect(module),
      source: module.__schema__(:source),
      primary_key: module.__schema__(:primary_key),
      fields: fields,
      associations: associations
    }
  end

  # Through associations have no :related. Follow the path to its last schema.
  defp related(%{through: path, owner: owner}) do
    Enum.reduce(path, owner, &related(&2.__schema__(:association, &1)))
  end

  defp related(%{related: module}), do: module

  defp assoc_type(%{cardinality: :one, relationship: :parent}), do: "belongs_to"
  defp assoc_type(%{cardinality: :one}), do: "has_one"
  defp assoc_type(%{cardinality: :many}), do: "has_many"
  defp assoc_type(_), do: "unknown"

  defp ecto_available? do
    Code.ensure_loaded?(Ecto.Schema)
  end
end
