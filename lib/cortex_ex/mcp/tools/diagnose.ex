defmodule CortexEx.MCP.Tools.Diagnose do
  @moduledoc false
  alias CortexEx.Diagnostics
  alias CortexEx.MCP.Tools.Inspection
  alias CortexEx.Diagnostics.{Cache, Conclusions}

  @max_limit 50

  def tools do
    [
      %{
        name: "diagnose",
        access: :read,
        description: """
        Check the local BEAM for resource pressure, scheduler backlog, long mailboxes,
        large processes and ETS tables, supervisor restart loops, callers blocked on
        one process, call deadlocks, allocator fragmentation and busy processes.
        Checks Thousand Island HTTP listeners for full connection partitions.
        Checks Telemetry registrations for repeated callbacks per event and missing exports.
        Checks VM and cgroup limits, observed throttling and OOM events when available.
        Includes memory categories, RSS when available, sampled GC activity and recorded heap trends. Never forces GC.
        Checks local Ecto PostgreSQL checkout queues without querying the database.
        Includes local Broadway failures and stage pressure, plus configured RabbitMQ queues and broker alarms.
        Returns ranked findings, evidence and next steps.
        Correlates findings with recent HTTP latency, errors, slow telemetry events,
        matching process logs and local Oban queue activity when available.
        Temporal overlap alone does not establish causation.
        BEAM samples are reused for up to 3 seconds per mode. Application signals refresh on each call.
        By default compare two samples 250 ms apart. No tracing or message contents.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties:
            Map.merge(Inspection.common(), properties())
            |> Map.put(:deep, %{
              type: "boolean",
              default: false,
              description:
                "Add an uncached passive profile. Requires pid. Never traces or forces GC."
            })
        },
        callback: &diagnose/1
      }
    ]
  end

  def diagnose(%{"deep" => true} = args) do
    {base, inspection} = Map.split(args, ["quick", "limit"])

    with {:ok, options} <- options(base),
         {:ok, run_profile} <- Inspection.prepare(:profile, Map.delete(inspection, "deep")),
         {:ok, json} <- run_exclusive(options.quick, options.limit),
         {:ok, profile} <- run_profile.() do
      json |> Jason.decode!() |> Map.put("profile", profile) |> Jason.encode()
    end
  end

  def diagnose(%{"deep" => false} = args), do: diagnose(Map.delete(args, "deep"))

  def diagnose(args) when is_map(args) do
    with {:ok, options} <- options(args), do: run_exclusive(options.quick, options.limit)
  end

  def diagnose(_), do: {:error, "Expected an object"}

  @doc false
  def properties do
    %{
      quick: %{type: "boolean", default: false, description: "Take a single sample."},
      limit: %{
        type: "integer",
        minimum: 1,
        maximum: @max_limit,
        default: 10,
        description: "Maximum findings to return."
      }
    }
  end

  @doc false
  def options(args) do
    quick = Map.get(args, "quick", false)
    limit = Map.get(args, "limit", 10)

    cond do
      Map.keys(args) -- ["quick", "limit"] != [] -> {:error, "Expected only quick and limit"}
      not is_boolean(quick) -> {:error, "quick must be a boolean"}
      limit not in 1..@max_limit -> {:error, "limit must be an integer from 1 to 50"}
      true -> {:ok, %{quick: quick, limit: limit}}
    end
  end

  # Only one diagnose runs per node at a time; concurrent calls fail fast
  # instead of queuing more full process scans.
  defp run_exclusive(quick, limit) do
    exclusive(fn -> run(quick, limit) end)
  end

  @doc false
  def exclusive(fun) do
    case :global.trans({__MODULE__, self()}, fun, [node()], 0) do
      :aborted -> {:error, "diagnose is already running; try again shortly"}
      result -> result
    end
  end

  # The caller holds the per-node lock. Cache only the bounded BEAM report,
  # never tracker data, and apply the requested limit before building conclusions.
  @doc false
  def run(quick, limit, collect \\ &Diagnostics.collect_report/2) do
    case Cache.get(quick) do
      {:hit, report, age} ->
        encode(report, limit, true, age)

      :miss ->
        report = collect.(quick, @max_limit)
        result = encode(report, limit, false, 0)
        Cache.put(quick, report)
        result
    end
  rescue
    e -> {:error, "diagnose failed: #{Exception.message(e)}"}
  end

  defp encode(report, limit, hit, age) do
    response =
      report
      |> Map.update!(:findings, &Enum.take(&1, limit))
      |> Map.put(:cache, %{hit: hit, age_ms: age})
      |> Conclusions.enrich()
      |> CortexEx.Recorder.attach_trend()
      |> CortexEx.Diagnostics.Memory.attach_signals(limit)

    {:ok, Jason.encode!(response)}
  end
end
