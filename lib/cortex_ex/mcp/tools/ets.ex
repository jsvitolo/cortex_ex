defmodule CortexEx.MCP.Tools.Ets do
  @moduledoc false
  alias CortexEx.Diagnostics.{Ets, EtsAnalysis}

  @table %{
    type: "string",
    minLength: 1,
    maxLength: 255,
    description: "Exact registered name or id from ets_tables"
  }
  @metadata %{table: @table}
  @analysis %{
    table: @table,
    limit: %{type: "integer", minimum: 1, maximum: 1000, default: 200},
    include_keys: %{
      type: "boolean",
      default: false,
      description:
        "Include short scalar keys for the largest rows and most frequent bag keys. Keys may contain sensitive data."
    }
  }

  def tools do
    [
      tool(
        "ets_table",
        :read,
        @metadata,
        "Inspect one ETS table's owner, heir, protection, key position and allocation without reading rows."
      ),
      tool(
        "ets_analysis",
        :read_data,
        @analysis,
        "Sample ETS object sizes and bag key frequencies in table order. Returns coverage and stop reason. Never returns row values."
      )
    ]
  end

  defp tool(name, access, properties, description) do
    %{
      name: name,
      access: access,
      description: description,
      inputSchema: %{
        type: "object",
        additionalProperties: false,
        required: ["table"],
        properties: properties
      },
      callback: &call(name, properties, &1)
    }
  end

  defp call(name, properties, %{"table" => table} = args) when is_binary(table) do
    limit = Map.get(args, "limit", 200)
    include_keys = Map.get(args, "include_keys", false)

    cond do
      Map.keys(args) -- Enum.map(Map.keys(properties), &to_string/1) != [] ->
        {:error, "Unexpected ETS parameter"}

      byte_size(table) > 1020 or String.length(table) not in 1..255 ->
        {:error, "Expected a table name or id"}

      limit not in 1..1000 ->
        {:error, "limit must be 1 to 1000"}

      not is_boolean(include_keys) ->
        {:error, "include_keys must be a boolean"}

      true ->
        with {:ok, id, meta} <- Ets.resolve(table) do
          case name do
            "ets_table" ->
              Jason.encode(meta)

            "ets_analysis" ->
              with {:ok, result} <- EtsAnalysis.run(id, meta, limit, include_keys),
                   do: Jason.encode(result)
          end
        end
    end
  end

  defp call(_, _, _), do: {:error, "Expected a table name or id"}
end
