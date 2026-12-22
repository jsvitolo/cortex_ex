defmodule CortexEx.MCP.Tools.Recording do
  @moduledoc false
  alias CortexEx.Recorder

  def tools do
    [
      tool(
        "record",
        :write,
        "Start or stop periodic BEAM recording, get status or capture a single snapshot. Reuses samples within the current interval.",
        %{
          action: %{
            type: "string",
            enum: ["start", "stop", "status", "capture"],
            default: "status"
          }
        },
        &record/1
      ),
      tool(
        "history",
        :read,
        "Recent samples with trends, PostgreSQL pools, ETS sizes and top processes by reductions. Use snapshot for mailbox PIDs.",
        %{limit: %{type: "integer", minimum: 1, maximum: 60, default: 10}},
        &history/1
      ),
      tool(
        "snapshot",
        :read,
        "Read the latest sample or a retained id. Pass from_id to compare metrics, matching ETS tables and PostgreSQL pools.",
        %{id: %{type: "integer", minimum: 1}, from_id: %{type: "integer", minimum: 1}},
        &snapshot/1
      ),
      tool(
        "wait_for_problem",
        :read,
        "Wait for a new VM, mailbox, PostgreSQL queue, saturation or growth alert type while recording, including ETS and HTTP p95.",
        %{timeout_ms: %{type: "integer", minimum: 1, maximum: 30000, default: 15000}},
        &wait/1
      )
    ]
  end

  defp tool(name, access, description, properties, callback) do
    %{
      name: name,
      access: access,
      description: description,
      inputSchema: %{type: "object", additionalProperties: false, properties: properties},
      callback: fn args ->
        if is_map(args) and Map.keys(args) -- Enum.map(Map.keys(properties), &to_string/1) == [] do
          case callback.(args) do
            {:error, _} = error -> error
            response -> {:ok, Jason.encode!(response)}
          end
        else
          {:error, "Invalid arguments for #{name}"}
        end
      end
    }
  end

  defp call(request, timeout \\ 5000) do
    GenServer.call(Recorder, request, timeout)
  catch
    :exit, _ -> {:error, "Recorder unavailable"}
  end

  defp record(args) do
    case Map.get(args, "action", "status") do
      "capture" -> call(:capture)
      "start" -> call(:start)
      "stop" -> call(:stop)
      "status" -> call(:status)
      _ -> {:error, "action must be start, stop, status or capture"}
    end
  end

  defp history(args) do
    limit = Map.get(args, "limit", 10)
    if limit in 1..60, do: call({:history, limit}), else: {:error, "limit must be 1 to 60"}
  end

  defp snapshot(args) do
    if Enum.all?(Map.values(args), &(is_integer(&1) and &1 > 0)) do
      call({:snapshot, args["id"], args["from_id"]})
    else
      {:error, "Sample IDs must be positive integers"}
    end
  end

  defp wait(args) do
    timeout = Map.get(args, "timeout_ms", 15000)

    if timeout in 1..30000 do
      call({:wait, timeout}, timeout + 5000)
    else
      {:error, "timeout_ms must be 1 to 30000"}
    end
  end
end
