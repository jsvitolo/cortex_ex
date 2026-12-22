defmodule CortexEx.MCP.Tools.Sockets do
  @moduledoc false
  alias CortexEx.RuntimeInspection

  @port %{
    type: "string",
    maxLength: 100,
    description: "Exact local #Port<...> or #Socket<...> from the inventory"
  }
  @window %{type: "integer", minimum: 50, maximum: 3000, default: 250}

  def tools do
    [
      %{
        name: "socket_tuning",
        access: :read,
        description:
          "Compare TCP and UDP counters, write waits and queues by owner. Reports active mode, buffers and TCP_NODELAY when supported. No addresses or payloads. Does not change options.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: %{port: @port, window_ms: @window}
        },
        callback: &call(:socket_tuning, &1)
      },
      %{
        name: "port_info",
        access: :read,
        description:
          "Inspect local sockets, BEAM drivers and external program ports. Returns IDs, owners, queues and counters without command lines or addresses.",
        inputSchema: %{type: "object", additionalProperties: false, properties: %{port: @port}},
        callback: &call(:port_info, &1)
      }
    ]
  end

  def valid_port?(id) when is_binary(id) and byte_size(id) <= 100,
    do: Regex.match?(~r/\A#Port<[0-9]+\.[0-9]+>\z/, id)

  def valid_port?(_), do: false

  defp call(mode, args) when is_map(args) do
    keys = if mode == :port_info, do: ["port"], else: ["port", "window_ms"]
    window = Map.get(args, "window_ms", 250)
    id = args["port"]

    cond do
      Map.keys(args) -- keys != [] ->
        {:error, "Unexpected parameter"}

      window not in 50..3000 ->
        {:error, "window_ms must be 50 to 3000"}

      Map.has_key?(args, "port") and
          not (valid_port?(id) or
                   (is_binary(id) and byte_size(id) <= 100 and
                      Regex.match?(~r/\A#Socket<[0-9.]+>\z/, id))) ->
        {:error, "Expected a local port or socket ID"}

      true ->
        duration = if mode == :port_info, do: 0, else: window

        with {:ok, result} <- RuntimeInspection.run(nil, duration, {mode, id}),
             do: Jason.encode(result)
    end
  end

  defp call(_, _), do: {:error, "Expected an object"}
end
