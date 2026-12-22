defmodule CortexEx.MCP.Tools.Inspection do
  @moduledoc false

  alias CortexEx.MCP.Tools.Runtime
  alias CortexEx.RuntimeInspection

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
  @trace %{
    module: %{type: "string", description: "Loaded module such as MyApp.Worker or lists"},
    function: %{type: "string"},
    arity: %{type: "integer", minimum: 0, maximum: 255},
    limit: %{type: "integer", minimum: 1, maximum: 100, default: 20}
  }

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
        name: "hot_spots",
        access: :intrusive,
        description: """
        Discover busy local processes by reduction deltas and sample their stacks.
        Returns own and inclusive active samples, stacks, waiting, GC and coverage.
        Estimates for the selected processes only, not CPU utilization.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @hot_spots,
          required: ~w(reason)
        },
        callback: &call(:hot_spots, &1)
      },
      %{
        name: "trace_calls",
        access: :intrusive,
        description:
          "Trace one exact function on one local PID in an isolated OTP 27+ session. Returns callers and timestamps without arguments or return values.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: Map.merge(@common, @trace),
          required: ~w(pid reason module function arity)
        },
        callback: &call(:trace, &1)
      },
      %{
        name: "call_latency",
        access: :intrusive,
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
        access: :intrusive,
        description:
          "Sample a local PID every 10 ms. Return frequent current functions, process statuses and reduction delta. Includes waiting time.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: @common,
          required: ~w(pid reason)
        },
        callback: &call(:profile, &1)
      }
    ]
  end

  def common, do: @common

  def call(mode, args) do
    with {:ok, run} <- prepare(mode, args), {:ok, result} <- run.(), do: Jason.encode(result)
  end

  def prepare(mode, args) when is_map(args) do
    props =
      case mode do
        :trace -> Map.merge(@common, @trace)
        :hot_spots -> @hot_spots
        _ -> @common
      end

    duration = Map.get(args, "duration_ms", 500)
    reason = args["reason"]

    cond do
      Map.keys(args) -- Enum.map(Map.keys(props), &to_string/1) != [] ->
        {:error, "Unexpected parameter"}

      not is_binary(reason) or String.trim(reason) == "" or String.length(reason) > 256 ->
        {:error, "reason must contain 1 to 256 characters"}

      duration not in 50..3000 ->
        {:error, "duration_ms must be 50 to 3000"}

      mode == :hot_spots ->
        limit = Map.get(args, "limit", 5)

        if limit in 1..10 do
          {:ok, fn -> RuntimeInspection.run(nil, duration, {:hot_spots, limit}) end}
        else
          {:error, "limit must be 1 to 10"}
        end

      true ->
        with {:ok, pid} <- target(args["pid"]), {:ok, operation} <- operation(mode, args) do
          {:ok, fn -> RuntimeInspection.run(pid, duration, operation) end}
        end
    end
  end

  def prepare(_, _), do: {:error, "Expected an object"}

  defp target(value) do
    with true <- is_binary(value) and byte_size(value) <= 64,
         pid when is_pid(pid) and node(pid) == node() <- Runtime.parse_pid(value),
         true <- Process.alive?(pid) do
      {:ok, pid}
    else
      _ -> {:error, "Expected a live local PID"}
    end
  end

  defp operation(mode, _) when mode in [:profile, :call_latency], do: {:ok, mode}

  defp operation(:trace, args) do
    limit = Map.get(args, "limit", 20)

    with true <- limit in 1..100 and args["arity"] in 0..255,
         name when is_binary(name) <- args["module"],
         fun when is_binary(fun) and fun != "_" <- args["function"],
         {mod, _} <-
           Enum.find(:code.all_loaded(), fn {m, _} ->
             m != :_ and name in [inspect(m), Atom.to_string(m)]
           end) do
      {:ok, {:trace, {mod, String.to_existing_atom(fun), args["arity"]}, limit}}
    else
      _ -> {:error, "Expected an exact loaded module, function, arity and limit of 1 to 100"}
    end
  rescue
    ArgumentError -> {:error, "Unknown function"}
  end
end
