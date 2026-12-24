defmodule CortexEx.MCP.Tools.Recording do
  @moduledoc false
  alias CortexEx.Recorder
  alias CortexEx.Recorder.{Archive, PoolHistory}

  def tools do
    [
      tool(
        "incident_history",
        :read,
        "Archived aggregate summaries, newest first. Defaults to incidents on this node. Filter by exact node, release version or ISO 8601 time range.",
        %{
          node: %{type: "string"},
          version: %{type: "string"},
          kind: %{type: "string", enum: ["incident", "snapshot", "all"]},
          since: %{type: "string", format: "date-time"},
          before: %{type: "string", format: "date-time"},
          limit: %{type: "integer", minimum: 1, maximum: 60, default: 10}
        },
        &archived/1
      ),
      tool(
        "incident_snapshot",
        :read_data,
        "Read one archived sample and its bounded evidence by UUID from incident_history. Use the same node.",
        %{id: %{type: "string", format: "uuid"}, node: %{type: "string"}},
        &archived_detail/1,
        ["id"]
      ),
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
        "Recent samples with Telemetry handler counts, VM settings, container CPU and memory pressure, trends, PostgreSQL pools, heap growth, GC activity, RSS, ETS sizes, top processes by reductions and aggregate counts from explicit hot_spots inspections. Set pipeline for Broadway history, rabbitmq_queue for queue history or repo for pool history, peak queue and HTTP p95 at that sample.",
        %{
          limit: %{type: "integer", minimum: 1, maximum: 60, default: 10},
          pipeline: %{type: "string", minLength: 1, description: "Exact Broadway pipeline name"},
          rabbitmq_queue: %{
            type: "string",
            minLength: 1,
            maxLength: 255,
            description: "Exact queue name from rabbitmq_queues"
          },
          repo: %{
            type: "string",
            minLength: 1,
            description: "Exact repo or standalone pool name from postgrex or history"
          },
          partition: %{
            type: "integer",
            minimum: 0,
            description: "Optional pool partition. Requires repo."
          }
        },
        &history/1
      ),
      tool(
        "snapshot",
        :read,
        "Read the latest sample or a retained id. Pass from_id to compare metrics, matching ETS tables, RabbitMQ queues and PostgreSQL pools.",
        %{id: %{type: "integer", minimum: 1}, from_id: %{type: "integer", minimum: 1}},
        &snapshot/1
      ),
      tool(
        "wait_for_problem",
        :read,
        "Wait for a new VM, mailbox, Broadway, RabbitMQ, PostgreSQL queue, saturation or growth alert type while recording, including ETS and HTTP p95.",
        %{timeout_ms: %{type: "integer", minimum: 1, maximum: 30000, default: 15000}},
        &wait/1
      )
    ]
  end

  defp tool(name, access, description, properties, callback, required \\ []) do
    %{
      name: name,
      access: access,
      description: description,
      inputSchema: %{
        type: "object",
        additionalProperties: false,
        properties: properties,
        required: required
      },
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
      "capture" ->
        call(:capture)

      "start" ->
        call(:start)

      "stop" ->
        call(:stop)

      "status" ->
        with %{running: _} = status <- call(:status),
             do: Map.put(status, :persistence, Archive.status())

      _ ->
        {:error, "action must be start, stop, status or capture"}
    end
  end

  defp archived(args) do
    with true <- valid_filter?(args, "node") and valid_filter?(args, "version"),
         true <- Map.get(args, "limit", 10) in 1..60,
         true <- Map.get(args, "kind", "incident") in ["incident", "snapshot", "all"],
         {:ok, since} <- timestamp(args, "since"),
         {:ok, before} <- timestamp(args, "before"),
         true <- is_nil(since) or is_nil(before) or DateTime.compare(since, before) == :lt do
      Archive.read(Map.merge(args, %{"since" => since, "before" => before}))
    else
      _ -> {:error, "Invalid incident filter or time range"}
    end
  end

  defp archived_detail(args) do
    id = args["id"]

    if valid_filter?(args, "node") and is_binary(id) and
         Regex.match?(~r/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i, id) do
      Archive.read(args)
    else
      {:error, "Expected an archived UUID and optional node"}
    end
  end

  defp valid_filter?(args, key), do: not Map.has_key?(args, key) or Archive.valid_name?(args[key])

  defp timestamp(args, key) do
    case Map.fetch(args, key) do
      :error ->
        {:ok, nil}

      {:ok, text} when is_binary(text) and byte_size(text) <= 40 ->
        case DateTime.from_iso8601(text) do
          {:ok, time, _} -> {:ok, time}
          _ -> :invalid
        end

      _ ->
        :invalid
    end
  end

  defp history(args) do
    limit = Map.get(args, "limit", 10)
    repo = args["repo"]
    partition = args["partition"]

    cond do
      limit not in 1..60 ->
        {:error, "limit must be 1 to 60"}

      Map.has_key?(args, "repo") and (not is_binary(repo) or String.trim(repo) == "") ->
        {:error, "repo must be a non-empty string"}

      Map.has_key?(args, "partition") and
          (is_nil(repo) or not is_integer(partition) or partition < 0) ->
        {:error, "partition requires repo and a non-negative integer"}

      Map.has_key?(args, "pipeline") ->
        name = args["pipeline"]

        if is_binary(name) and String.trim(name) != "" and is_nil(repo) and
             not Map.has_key?(args, "rabbitmq_queue") do
          with %{samples: samples} = history <- call({:history, limit}) do
            rows =
              for sample <- samples do
                pipeline =
                  Enum.find(get_in(sample, [:broadway, :pipelines]) || [], &(&1.name == name))

                queue =
                  if pipeline && pipeline.queue,
                    do:
                      Enum.find(
                        get_in(sample, [:rabbitmq, :queues]) || [],
                        &(&1.name == pipeline.queue)
                      )

                %{
                  id: sample.id,
                  at: sample.at,
                  http_p95_ms: sample.metrics.http_p95_ms,
                  pipeline: pipeline,
                  queue: queue
                }
              end

            %{history | samples: rows, trend: nil}
          end
        else
          {:error, "pipeline requires an exact name without repo or rabbitmq_queue"}
        end

      Map.has_key?(args, "rabbitmq_queue") ->
        name = args["rabbitmq_queue"]

        if is_nil(repo) and CortexEx.MCP.Tools.RabbitMQ.valid_queue?(name) do
          with %{samples: _} = history <- call({:history, limit}),
               do: CortexEx.Recorder.QueueHistory.filter(history, name)
        else
          {:error, "rabbitmq_queue requires an exact queue name and cannot be combined with repo"}
        end

      is_nil(repo) ->
        with %{samples: samples} = history <- call({:history, limit}) do
          summaries =
            for sample <- samples do
              case sample[:rabbitmq] do
                nil -> sample
                data -> %{sample | rabbitmq: CortexEx.Diagnostics.RabbitMQ.summary(data)}
              end
            end

          %{history | samples: summaries}
        end

      true ->
        with %{samples: _} = history <- call({:history, limit}) do
          PoolHistory.filter(history, repo, partition)
        end
    end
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
