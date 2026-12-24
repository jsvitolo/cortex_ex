defmodule CortexEx.MCP.Tools do
  @moduledoc false

  alias CortexEx.MCP.Tools.RunCheck

  @tool_modules [
    CortexEx.MCP.Tools.Xref,
    CortexEx.MCP.Tools.Ecto,
    CortexEx.MCP.Tools.Postgrex,
    CortexEx.MCP.Tools.RabbitMQ,
    CortexEx.MCP.Tools.Broadway,
    CortexEx.MCP.Tools.Routes,
    CortexEx.MCP.Tools.Bandit,
    CortexEx.MCP.Tools.Contexts,
    CortexEx.MCP.Tools.Eval,
    CortexEx.MCP.Tools.Docs,
    CortexEx.MCP.Tools.Restarts,
    CortexEx.MCP.Tools.Errors,
    CortexEx.MCP.Tools.Logs,
    CortexEx.MCP.Tools.Requests,
    CortexEx.MCP.Tools.Runtime,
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
    for tool <- list_all(), allowed?(permissions, tool.access) do
      if tool.name == "run_check" and allowed?(permissions, :intrusive),
        do: RunCheck.tool(true),
        else: tool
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
        if allowed?(permissions, tool.access) or
             CortexEx.BreakGlass.authorize(permissions, identity, tool.access, name) do
          case tool.callback do
            fun when is_function(fun, 2) -> fun.(arguments, identity)
            fun -> fun.(arguments)
          end
        else
          {:error, {:forbidden, tool.access}}
        end
    end
  end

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
