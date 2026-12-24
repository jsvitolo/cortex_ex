defmodule CortexEx.MCP.Tools.LiveView do
  @moduledoc false
  alias CortexEx.Diagnostics.LiveView
  alias CortexEx.MCP.Tools.Runtime

  def tools do
    if live_view_available?() do
      [
        %{
          name: "liveview_diagnose",
          access: :read,
          description:
            "Group active LiveViews by module and compare process memory across recent callbacks. Rank callback latency by p95. With read_data, assign_sizes=true measures one PID without returning values.",
          inputSchema: %{
            type: "object",
            additionalProperties: false,
            properties: %{
              pid: %{type: "string", description: "Exact local LiveView PID"},
              limit: %{type: "integer", minimum: 1, maximum: 50, default: 10},
              window_seconds: %{type: "integer", minimum: 1, maximum: 3600, default: 60},
              assign_sizes: %{
                type: "boolean",
                default: false,
                description: "Estimate serialized sizes. Requires pid and read_data."
              },
              compare_ms: %{
                type: "integer",
                minimum: 50,
                maximum: 1000,
                description:
                  "Take a second assign size sample after this interval. Requires assign_sizes."
              }
            }
          },
          callback: &LiveView.run/1
        },
        %{
          name: "live_views",
          access: :read,
          description: """
          Lists all active Phoenix.LiveView processes.
          Reports PID, module and transport PID without reading socket state.
          Only available when Phoenix.LiveView is loaded.
          """,
          inputSchema: %{type: "object", properties: %{}},
          callback: &live_views/1
        },
        %{
          name: "live_view_assigns",
          access: :read_data,
          description: """
          Returns the assigns of a specific LiveView process by PID.
          Large values are truncated. Only available when Phoenix.LiveView is loaded.
          """,
          inputSchema: %{
            type: "object",
            required: ["pid"],
            properties: %{
              pid: %{
                type: "string",
                description: "PID string (e.g., '#PID<0.123.0>' or '0.123.0')"
              }
            }
          },
          callback: &live_view_assigns/1
        }
      ]
    else
      []
    end
  end

  # ── live_views ────────────────────────────────────────────────

  def live_views(_args) do
    if not live_view_available?() do
      {:error, "Phoenix.LiveView is not available in this application"}
    else
      entries =
        Process.list()
        |> Enum.map(&build_entry/1)
        |> Enum.reject(&is_nil/1)

      {:ok, Jason.encode!(entries, pretty: true)}
    end
  rescue
    e -> {:error, "live_views failed: #{Exception.message(e)}"}
  end

  # ── live_view_assigns ─────────────────────────────────────────

  def live_view_assigns(%{"pid" => pid_str}) do
    if not live_view_available?() do
      {:error, "Phoenix.LiveView is not available in this application"}
    else
      with {:ok, pid} <- Runtime.live_local_pid(pid_str),
           true <- live_view?(pid) do
        get_assigns(pid)
      else
        false -> {:error, "Expected a LiveView process"}
        error -> error
      end
    end
  end

  def live_view_assigns(_), do: {:error, "pid parameter is required"}

  # ── Detection ─────────────────────────────────────────────────

  def live_view?(pid) when is_pid(pid), do: LiveView.identity(pid) != nil
  def live_view?(_), do: false

  defp live_view_available?, do: Code.ensure_loaded?(Phoenix.LiveView)

  defp build_entry(pid) do
    if identity = LiveView.identity(pid) do
      {view, transport} = identity

      %{
        pid: inspect(pid),
        module: inspect(view),
        transport_pid: if(transport, do: inspect(transport))
      }
    end
  end

  defp safe_get_socket(pid) do
    try do
      state = :sys.get_state(pid, 500)
      extract_socket_from_state(state)
    rescue
      _ -> nil
    catch
      :exit, _ -> nil
    end
  end

  defp extract_socket_from_state(state) when is_map(state) do
    cond do
      match?(%{socket: _}, state) -> Map.get(state, :socket)
      match?(%{__struct__: _, assigns: _}, state) -> state
      true -> nil
    end
  end

  defp extract_socket_from_state(state) when is_tuple(state) do
    state
    |> Tuple.to_list()
    |> Enum.find_value(fn
      %{assigns: _} = s -> s
      _ -> nil
    end)
  end

  defp extract_socket_from_state(_), do: nil

  defp get_assigns_map(nil), do: %{}
  defp get_assigns_map(%{assigns: assigns}) when is_map(assigns), do: assigns
  defp get_assigns_map(_), do: %{}

  defp extract_module(%{view: mod}) when is_atom(mod),
    do: inspect(mod) |> String.replace("Elixir.", "")

  defp extract_module(%{__struct__: mod}) when is_atom(mod),
    do: inspect(mod) |> String.replace("Elixir.", "")

  defp extract_module(_), do: "unknown"

  defp get_assigns(pid) do
    socket = safe_get_socket(pid)
    assigns = socket |> get_assigns_map() |> CortexEx.Redact.term()

    truncated =
      Enum.into(assigns, %{}, fn {k, v} ->
        {to_string(k), truncate_value(v)}
      end)

    result = %{
      pid: inspect(pid),
      module: extract_module(socket),
      assigns: truncated
    }

    {:ok, Jason.encode!(result, pretty: true)}
  rescue
    e -> {:error, "Failed to fetch assigns: #{Exception.message(e)}"}
  end

  defp truncate_value(v)
       when is_binary(v) or is_integer(v) or is_float(v) or is_boolean(v) or is_nil(v) do
    if is_binary(v) and byte_size(v) > 500 do
      binary_part(v, 0, 500) <> "... [truncated]"
    else
      v
    end
  end

  defp truncate_value(v) when is_atom(v), do: v

  defp truncate_value(v) when is_list(v) do
    if length(v) > 50 do
      (Enum.take(v, 50) |> Enum.map(&truncate_value/1)) ++
        ["... [truncated #{length(v) - 50} more items]"]
    else
      Enum.map(v, &truncate_value/1)
    end
  end

  defp truncate_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp truncate_value(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp truncate_value(%Date{} = d), do: Date.to_iso8601(d)

  defp truncate_value(v) when is_map(v) do
    cond do
      match?(%{__struct__: _}, v) ->
        inspect(v, limit: 20, printable_limit: 300)

      map_size(v) > 30 ->
        v
        |> Enum.take(30)
        |> Enum.into(%{}, fn {k, val} -> {to_string(k), truncate_value(val)} end)
        |> Map.put("__truncated__", "#{map_size(v) - 30} more keys omitted")

      true ->
        Enum.into(v, %{}, fn {k, val} -> {to_string(k), truncate_value(val)} end)
    end
  end

  defp truncate_value(v), do: inspect(v, limit: 20, printable_limit: 300)
end
