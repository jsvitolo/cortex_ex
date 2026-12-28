defmodule CortexEx.MCP.Tools do
  @moduledoc false

  alias CortexEx.MCP.Tools.RunCheck

  @tool_modules [
    CortexEx.MCP.Tools.Xref,
    CortexEx.MCP.Tools.Ecto,
    CortexEx.MCP.Tools.Postgrex,
    CortexEx.MCP.Tools.RabbitMQ,
    CortexEx.MCP.Tools.EMQX,
    CortexEx.MCP.Tools.Broadway,
    CortexEx.MCP.Tools.Routes,
    CortexEx.MCP.Tools.Bandit,
    CortexEx.MCP.Tools.Ranch,
    CortexEx.MCP.Tools.Mnesia,
    CortexEx.MCP.Tools.Contexts,
    CortexEx.MCP.Tools.Eval,
    CortexEx.MCP.Tools.Docs,
    CortexEx.MCP.Tools.Restarts,
    CortexEx.MCP.Tools.Errors,
    CortexEx.MCP.Tools.Logs,
    CortexEx.MCP.Tools.Requests,
    CortexEx.MCP.Tools.Runtime,
    CortexEx.MCP.Tools.RuntimeCode,
    CortexEx.MCP.Tools.Benchmark,
    CortexEx.MCP.Tools.Ets,
    CortexEx.MCP.Tools.Sockets,
    CortexEx.MCP.Tools.Diagnose,
    RunCheck,
    CortexEx.MCP.Tools.Cluster,
    CortexEx.MCP.Tools.BreakGlass,
    CortexEx.MCP.Tools.CrashDump,
    CortexEx.MCP.Tools.Inspection,
    CortexEx.MCP.Tools.Memory,
    CortexEx.MCP.Tools.VMConfig,
    CortexEx.MCP.Tools.Recording,
    CortexEx.MCP.Tools.Oban,
    CortexEx.MCP.Tools.Config,
    CortexEx.MCP.Tools.Telemetry,
    CortexEx.MCP.Tools.TelemetryHandlers,
    CortexEx.MCP.Tools.LiveView,
    CortexEx.MCP.Tools.PubSub,
    CortexEx.MCP.Tools.Tests,
    CortexEx.MCP.Tools.CortexBridge,
    CortexEx.MCP.Tools.Migrations,
    CortexEx.MCP.Tools.Hex
  ]

  def list_all do
    Enum.flat_map(@tool_modules, fn mod ->
      if Code.ensure_loaded?(mod), do: mod.tools(), else: []
    end)
    # Tools without an explicit access level are treated as :write (fail closed).
    |> Enum.map(&Map.put_new(&1, :access, :write))
  end

  @doc "Tools visible to a caller with the given permissions."
  def list_for(permissions) do
    for tool <- list_all(), allowed?(permissions, required_access(tool, permissions)) do
      cond do
        tool.name == "run_check" and allowed?(permissions, :intrusive) ->
          RunCheck.tool(true)

        tool.name == "liveview_diagnose" and not allowed?(permissions, :read_data) ->
          update_in(tool.inputSchema.properties, &Map.drop(&1, [:assign_sizes, :compare_ms]))

        tool.name in ["postgrex", "oban_diagnose"] and not allowed?(permissions, :read_data) ->
          update_in(tool.inputSchema.properties, &Map.delete(&1, :server))

        true ->
          tool
      end
    end
  end

  def call(name, arguments), do: call(name, arguments, :admin)

  def call(name, arguments, permissions), do: call(name, arguments, permissions, nil)

  # A discovery snapshot is not proof that a temporary grant is still active.
  def call(name, arguments, {:member, %{permanent: flags}}, identity),
    do: call(name, arguments, {:member, flags}, identity)

  # Route active checks through the original authorization and grant checks.
  def call("run_check", %{"check" => check} = arguments, permissions, identity) do
    if RunCheck.intrusive?(check) do
      with {:ok, json} <- call(check, Map.delete(arguments, "check"), permissions, identity),
           {:ok, details} <- Jason.decode(json) do
        Jason.encode(%{check: check, mode: :intrusive, details: details})
      end
    else
      dispatch("run_check", arguments, permissions, identity)
    end
  end

  def call(name, arguments, permissions, identity),
    do: dispatch(name, arguments, permissions, identity)

  defp dispatch(name, arguments, permissions, identity) do
    case Enum.find(list_all(), &(&1.name == name)) do
      nil ->
        {:error, "Unknown tool: #{name}"}

      tool ->
        access =
          case {name, arguments} do
            {"liveview_diagnose", %{"assign_sizes" => true}} ->
              :read_data

            {tool_name, %{"server" => true}} when tool_name in ["postgrex", "oban_diagnose"] ->
              :read_data

            _ ->
              required_access(tool, permissions)
          end

        if allowed?(permissions, access) or
             CortexEx.BreakGlass.authorize(permissions, identity, access, name) do
          case tool.callback do
            fun when is_function(fun, 2) -> fun.(arguments, identity)
            fun -> fun.(arguments)
          end
        else
          {:error, {:forbidden, access}}
        end
    end
  end

  # Check permanent write access before considering a temporary intrusive grant.
  defp required_access(%{requires_write: true, access: access}, permissions) do
    if allowed?(permissions, :write), do: access, else: :write
  end

  defp required_access(tool, _permissions), do: tool.access

  # :read returns metadata; :read_data returns application data (state, rows,
  # params, log and error text); :write changes something.
  defp allowed?(:admin, _access), do: true
  defp allowed?({:member, _}, :read), do: true

  defp allowed?({:member, %{write: write, read_data: read_data}}, :read_data),
    do: write or read_data

  defp allowed?({:member, %{write: write}}, :write), do: write
  defp allowed?({:member, %{intrusive: true}}, :intrusive), do: true
  defp allowed?(_, _), do: false
end
