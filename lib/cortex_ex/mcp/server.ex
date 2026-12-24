defmodule CortexEx.MCP.Server do
  @moduledoc false

  alias CortexEx.Audit
  alias CortexEx.Identity
  alias CortexEx.MCP.Tools
  alias CortexEx.MCP.Tools.Inspection
  alias CortexEx.Users

  def handle_request(req), do: handle_request(req, nil)

  def handle_request(%{"method" => "initialize"} = req, _identity) do
    %{
      "jsonrpc" => "2.0",
      "id" => req["id"],
      "result" => %{
        "protocolVersion" => "2024-11-05",
        "serverInfo" => %{
          "name" => "cortex_ex",
          "version" => Mix.Project.config()[:version] || "0.1.0"
        },
        "capabilities" => %{"tools" => %{}}
      }
    }
  end

  def handle_request(%{"method" => "notifications/initialized"}, _identity) do
    # Notification -- no response
    nil
  end

  def handle_request(%{"method" => "tools/list"} = req, identity) do
    case permissions(identity) do
      :denied ->
        unauthorized(req)

      perms ->
        tools =
          perms
          |> Tools.list_for()
          |> Enum.reject(&(is_nil(identity) and &1.access == :admin))
          |> Enum.map(&Map.take(&1, [:name, :description, :inputSchema]))

        %{
          "jsonrpc" => "2.0",
          "id" => req["id"],
          "result" => %{"tools" => tools}
        }
    end
  end

  def handle_request(%{"method" => "tools/call", "params" => params} = req, identity) do
    name = params["name"]
    arguments = params["arguments"] || %{}

    case call_permissions(identity) do
      :denied ->
        if name in ["crash_dump", "break_glass", "benchmark"] or
             Inspection.audit_operation(name, arguments),
           do: audit(identity, name, arguments, {:error, {:forbidden, :membership}})

        unauthorized(req)

      perms ->
        result = Tools.call(name, arguments, perms, identity)
        audit(identity, name, arguments, result)

        case result do
          {:ok, value} ->
            tool_result(req, to_string(value), false)

          {:error, {:forbidden, :admin}} ->
            tool_result(req, "Access denied: this tool requires admin access.", true)

          {:error, {:forbidden, :intrusive}} ->
            tool_result(req, "Access denied: this operation requires can_intrusive.", true)

          {:error, {:forbidden, :read_data}} ->
            tool_result(
              req,
              "Access denied: this tool returns application data and requires data access (can_read_data).",
              true
            )

          {:error, {:forbidden, _}} ->
            tool_result(req, "Access denied: this tool requires write permission.", true)

          {:error, reason} ->
            tool_result(req, "Error: #{reason}", true)
        end
    end
  end

  def handle_request(%{"method" => "ping"} = req, _identity) do
    %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{}}
  end

  # Unknown methods with id get error response
  def handle_request(%{"id" => id, "method" => method}, _identity) when not is_nil(id) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32601, "message" => "Method not found", "data" => method}
    }
  end

  # Notifications (no id) -- never respond
  def handle_request(_, _identity), do: nil

  # nil identity means auth is disabled (open/dev mode) — full access.
  defp permissions(nil), do: :admin
  defp permissions(%Identity{email: email}), do: Users.get_permissions(email)

  defp call_permissions(nil), do: :admin
  defp call_permissions(%Identity{email: email}), do: Users.permanent_permissions(email)

  # Never persist a submitted ID, path or unexpected arguments, even on denial.
  defp audit(identity, tool, _, result) when tool in ["crash_dump", "break_glass", "benchmark"] do
    actor = if identity, do: identity.email, else: "unauthenticated"
    audit_call(actor, tool, %{}, result)
  end

  defp audit(nil, name, arguments, result) do
    if Inspection.audit_operation(name, arguments),
      do: audit_call("unauthenticated", name, arguments, result)

    :ok
  end

  defp audit(%Identity{email: email}, name, arguments, result),
    do: audit_call(email, name, arguments, result)

  defp audit_call(email, name, arguments, result) do
    status =
      case result do
        {:ok, _} -> :ok
        {:error, {:forbidden, _}} -> :denied
        {:error, _} -> :error
      end

    case Inspection.audit_operation(name, arguments) do
      nil ->
        Audit.tool_call(email, name, arguments, status)

      {kind, access} ->
        args =
          if is_map(arguments),
            do:
              Map.take(
                arguments,
                ~w(reason check pid duration_ms threshold_ms module function arity limit exceptions_only deep event)
              ),
            else: %{}

        args =
          if kind == "trace_port" and is_map(arguments) and
               Tools.Sockets.valid_port?(arguments["port"]),
             do: Map.put(args, "port", arguments["port"]),
             else: args

        reason = if is_binary(args["reason"]), do: String.slice(args["reason"], 0, 256)

        metadata = %{
          reason: reason,
          requested: kind,
          access: access,
          enabled: if(status == :ok, do: [kind], else: [])
        }

        Audit.tool_call(email, name, args, status, metadata)
    end
  end

  defp tool_result(req, text, is_error) do
    result = %{"content" => [%{"type" => "text", "text" => text}]}
    result = if is_error, do: Map.put(result, "isError", true), else: result

    %{"jsonrpc" => "2.0", "id" => req["id"], "result" => result}
  end

  defp unauthorized(req) do
    %{
      "jsonrpc" => "2.0",
      "id" => req["id"],
      "error" => %{
        "code" => -32001,
        "message" => "Unauthorized",
        "data" => "email not in allowlist"
      }
    }
  end
end
