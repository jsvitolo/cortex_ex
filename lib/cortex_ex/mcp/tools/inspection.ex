defmodule CortexEx.MCP.Tools.Inspection do
  @moduledoc false

  alias CortexEx.MCP.Tools.{Runtime, TelemetryHandlers}
  alias CortexEx.RuntimeInspection

  # One policy for discovery, dispatch, audit classification and required reasons.
  @access %{
    profile: :read,
    hot_spots: :read,
    bandit_watch: :intrusive,
    telemetry_handlers_watch: :intrusive,
    profile_functions: :intrusive,
    message_queues: :intrusive,
    trace_calls: :intrusive,
    scheduler_time: :intrusive,
    long_schedules: :intrusive,
    trace_port: :intrusive,
    call_latency: :intrusive,
    force_gc: :intrusive
  }
  @by_name Map.new(@access, fn {mode, access} -> {Atom.to_string(mode), access} end)

  def audit_operation("run_check", %{"check" => name}) do
    if CortexEx.MCP.Tools.RunCheck.intrusive?(name),
      do: {name, Map.fetch!(@by_name, name)},
      else: nil
  end

  def audit_operation("diagnose", %{"deep" => true}), do: {"profile", @access.profile}
  def audit_operation(name, _) when is_map_key(@by_name, name), do: {name, @by_name[name]}
  def audit_operation(_, _), do: nil

  @common %{
    pid: %{type: "string", description: "Live local PID such as #PID<0.123.0>"},
    reason: %{
      type: "string",
      minLength: 1,
      maxLength: 256,
      description: "Incident or justification for audit"
    },
    duration_ms: %{type: "integer", minimum: 50, maximum: 3000, default: 500}
  }
  @window Map.delete(@common, :pid)
  @long Map.put(@window, :threshold_ms, %{type: "integer", minimum: 1, maximum: 1000, default: 10})
  @port_trace Map.put(@window, :port, %{
                type: "string",
                maxLength: 100,
                description:
                  "An exact #Port<...>. Omit for all BEAM ports on nodes with up to 256 ports."
              })
  @watch @common |> Map.delete(:pid) |> Map.put(:event, TelemetryHandlers.event_schema())
  @gc Map.take(@common, [:pid, :reason])
  @gc_timeout 1000
  @trace %{
    module: %{type: "string", description: "Loaded module such as MyApp.Worker or lists"},
    function: %{type: "string"},
    arity: %{type: "integer", minimum: 0, maximum: 255},
    limit: %{type: "integer", minimum: 1, maximum: 100, default: 20}
  }

  @calls Map.merge(@common, @trace)
         |> Map.put(:exceptions_only, %{
           type: "boolean",
           default: false,
           description: "Only report escaping exceptions, by class"
         })
  @queues Map.put(@common, :limit, %{type: "integer", minimum: 1, maximum: 1000, default: 500})

  @hot_spots @common
             |> Map.delete(:pid)
             |> Map.put(:limit, %{
               type: "integer",
               minimum: 1,
               maximum: 10,
               default: 5,
               description: "Maximum processes to sample and entries per ranking"
             })

  def tools do
    [
      %{
        name: "scheduler_time",
        access: @access.scheduler_time,
        description:
          "Measure node-wide scheduler and I/O poll thread time by microstate without resetting counters. Requires an audit reason.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @window,
          required: ["reason"]
        },
        callback: &call(:scheduler_time, &1)
      },
      %{
        name: "long_schedules",
        access: @access.long_schedules,
        description:
          "Capture up to 100 uninterrupted process or port executions in an isolated OTP 28+ session. Requires an audit reason.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @long,
          required: ["reason"]
        },
        callback: &call(:long_schedules, &1)
      },
      %{
        name: "trace_port",
        access: @access.trace_port,
        description:
          "Count BEAM port opens and closes in an isolated OTP 27+ session for up to 200 lifecycle events. Estimate traffic from port counters without tracing payloads. Requires an audit reason.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @port_trace,
          required: ["reason"]
        },
        callback: &call(:trace_port, &1)
      },
      %{
        name: "bandit_watch",
        access: @access.bandit_watch,
        description:
          "Temporarily count node-wide Thousand Island admissions and failures, Phoenix endpoint and channel activity alongside tracked HTTP latency. Requires an audit reason.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @window,
          required: ["reason"]
        },
        callback: &call(:bandit_watch, &1)
      },
      %{
        name: "telemetry_handlers_watch",
        access: @access.telemetry_handlers_watch,
        description: """
        Watch an exact Telemetry event. Temporarily attach a failure observer,
        compare registrations and sample callback stacks every 20 ms.
        Shared functions can also run for other events. Requires a reason.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @watch,
          required: ~w(event reason)
        },
        callback: &call(:telemetry_handlers_watch, &1)
      },
      %{
        name: "hot_spots",
        access: @access.hot_spots,
        description: """
        Discover busy local processes by reduction deltas and sample their stacks.
        Returns own and inclusive active samples, stacks, waiting, GC and coverage.
        Estimates for the selected processes only, not CPU utilization.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @hot_spots,
          required: []
        },
        callback: &call(:hot_spots, &1)
      },
      %{
        name: "force_gc",
        access: @access.force_gc,
        description: """
        Request a major garbage collection for one live local PID. May pause the
        target. Requires an audit reason. A timeout does not cancel the request.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @gc,
          required: ~w(pid reason)
        },
        callback: &call(:force_gc, &1)
      },
      %{
        name: "profile_functions",
        access: @access.profile_functions,
        description:
          "Profile one loaded module on one local PID. Supply function and arity together to narrow the scope. Returns a call tree, own time and allocations where available. Requires OTP 27+ and an audit reason.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: Map.merge(@common, @trace),
          required: ~w(pid module reason)
        },
        callback: &call(:profile_functions, &1)
      },
      %{
        name: "message_queues",
        access: @access.message_queues,
        description:
          "Rank incoming messages by sender for one live local PID. Compare arrivals with net queue growth. Requires OTP 27+ and an audit reason.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @queues,
          required: ~w(pid reason)
        },
        callback: &call(:message_queues, &1)
      },
      %{
        name: "trace_calls",
        access: @access.trace_calls,
        description:
          "Trace one exact function on one local PID in an isolated OTP 27+ session. Returns callers and timestamps or, with exceptions_only, exception classes and timestamps.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @calls,
          required: ~w(pid reason module function arity)
        },
        callback: &call(:trace_calls, &1)
      },
      %{
        name: "call_latency",
        access: @access.call_latency,
        description: """
        Measure one local GenServer on supported OTP 27+ runtimes. Separate mailbox wait
        from time to direct reply in microseconds by operation tag (p50, p95, max).
        Excludes incomplete and deferred calls. Stops at 300 events. Request terms
        pass through the isolated tracer. Only atom labels and aggregates are returned.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @common,
          required: ~w(pid reason)
        },
        callback: &call(:call_latency, &1)
      },
      %{
        name: "profile",
        access: @access.profile,
        description:
          "Sample a local PID every 10 ms. Return frequent current functions, process statuses and reduction delta. Includes waiting time.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @common,
          required: ~w(pid)
        },
        callback: &call(:profile, &1)
      }
    ]
  end

  def common, do: @common
  def scheduler_properties, do: @long

  def call(mode, args) do
    with {:ok, run} <- prepare(mode, args), {:ok, result} <- run.(), do: Jason.encode(result)
  end

  def prepare(mode, args) when is_map(args) do
    props =
      case mode do
        :scheduler_time -> @window
        :long_schedules -> @long
        :bandit_watch -> @window
        :trace_port -> @port_trace
        :telemetry_handlers_watch -> @watch
        :force_gc -> @gc
        :profile_functions -> Map.merge(@common, @trace)
        :trace_calls -> @calls
        :message_queues -> @queues
        :hot_spots -> @hot_spots
        _ -> @common
      end

    duration = if mode == :force_gc, do: @gc_timeout, else: Map.get(args, "duration_ms", 500)
    reason = args["reason"]

    cond do
      Map.keys(args) -- Enum.map(Map.keys(props), &to_string/1) != [] ->
        {:error, "Unexpected parameter"}

      (Map.fetch!(@access, mode) == :intrusive or Map.has_key?(args, "reason")) and
          (not is_binary(reason) or String.trim(reason) == "" or String.length(reason) > 256) ->
        {:error, "reason must contain 1 to 256 characters"}

      duration not in 50..3000 ->
        {:error, "duration_ms must be 50 to 3000"}

      mode == :scheduler_time ->
        {:ok, fn -> RuntimeInspection.run(nil, duration, :scheduler_time) end}

      mode == :long_schedules ->
        threshold = Map.get(args, "threshold_ms", 10)

        if threshold in 1..1000 do
          {:ok, fn -> RuntimeInspection.run(nil, duration, {:long_schedules, threshold}) end}
        else
          {:error, "threshold_ms must be 1 to 1000"}
        end

      mode == :trace_port ->
        id = args["port"]

        if not Map.has_key?(args, "port") or CortexEx.MCP.Tools.Sockets.valid_port?(id) do
          {:ok, fn -> RuntimeInspection.run(nil, duration, {:trace_port, id}) end}
        else
          {:error, "Expected a BEAM port ID"}
        end

      mode == :bandit_watch ->
        {:ok, fn -> RuntimeInspection.run(nil, duration, :bandit_watch) end}

      mode == :telemetry_handlers_watch ->
        with {:ok, event} <- TelemetryHandlers.event(args["event"]) do
          {:ok,
           fn -> RuntimeInspection.run(nil, duration, {:telemetry_handlers_watch, event}) end}
        end

      mode == :hot_spots ->
        limit = Map.get(args, "limit", 5)

        if limit in 1..10 do
          {:ok, fn -> RuntimeInspection.run(nil, duration, {:hot_spots, limit}) end}
        else
          {:error, "limit must be 1 to 10"}
        end

      true ->
        with {:ok, pid} <- Runtime.live_local_pid(args["pid"]),
             {:ok, operation} <- operation(mode, args) do
          {:ok, fn -> RuntimeInspection.run(pid, duration, operation) end}
        end
    end
  end

  def prepare(_, _), do: {:error, "Expected an object"}

  defp operation(mode, _) when mode in [:profile, :call_latency, :force_gc], do: {:ok, mode}

  defp operation(:message_queues, args) do
    limit = Map.get(args, "limit", 500)

    if limit in 1..1000,
      do: {:ok, {:message_queues, limit}},
      else: {:error, "limit must be 1 to 1000"}
  end

  defp operation(:trace_calls, %{"exceptions_only" => flag}) when not is_boolean(flag),
    do: {:error, "exceptions_only must be a boolean"}

  defp operation(mode, args) when mode in [:trace_calls, :profile_functions] do
    limit = Map.get(args, "limit", 20)
    name = args["module"]

    with true <- limit in 1..100 and is_binary(name),
         {mod, _} <-
           Enum.find(:code.all_loaded(), fn {m, _} ->
             m != :_ and name in [inspect(m), Atom.to_string(m)]
           end),
         {:ok, target} <- target(mode, mod, args) do
      kind =
        case mode do
          :profile_functions -> :profile_functions
          :trace_calls -> if args["exceptions_only"], do: :exceptions, else: :trace
        end

      {:ok, {kind, target, limit}}
    else
      _ -> {:error, "Expected a loaded module, valid function scope and limit of 1 to 100"}
    end
  end

  defp target(:profile_functions, mod, args)
       when not is_map_key(args, "function") and not is_map_key(args, "arity"),
       do: {:ok, {mod, :_, :_}}

  defp target(_, mod, %{"function" => fun, "arity" => arity})
       when is_binary(fun) and fun != "_" and arity in 0..255 do
    {:ok, {mod, String.to_existing_atom(fun), arity}}
  rescue
    ArgumentError -> :error
  end

  defp target(_, _, _), do: :error
end
