defmodule CortexEx.MCP.Tools.RuntimeCode do
  @moduledoc false
  alias CortexEx.Diagnostics.{ModuleCode, RuntimeCode}
  alias CortexEx.MCP.Tools.Runtime

  @common %{
    module: %{
      type: "string",
      description: "Exact loaded module name, e.g. MyApp.Worker or crypto"
    },
    limit: %{type: "integer", minimum: 1, maximum: 100, default: 20}
  }

  def tools do
    [
      %{
        name: "module_code",
        access: :read_data,
        description:
          "Locate Elixir definitions and macro expansion metadata in a loaded module. Falls back to live exports when matching debug info is unavailable.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          required: ["module"],
          properties:
            Map.merge(@common, %{
              function: %{type: "string", description: "Exact function or macro name"},
              arity: %{
                type: "integer",
                minimum: 0,
                maximum: 255,
                description: "Requires function"
              }
            })
        },
        callback: &module_code/1
      },
      %{
        name: "stale_code",
        access: :read,
        description:
          "Compare loaded modules with the BEAM on the code path and sample local processes for direct references to old code without forcing GC. PID filters reference checks only.",
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          properties: Map.put(@common, :pid, %{type: "string", description: "Live local PID"})
        },
        callback: &run(:stale, &1)
      },
      %{
        name: "native_code",
        access: :read,
        description:
          "List loaded modules with NIFs and sample native function names and arities. No library paths.",
        inputSchema: %{type: "object", additionalProperties: false, properties: @common},
        callback: &run(:native, &1)
      }
    ]
  end

  defp module_code(%{"module" => _} = args) do
    limit = Map.get(args, "limit", 20)

    with true <- Map.keys(args) -- ~w(module function arity limit) == [],
         true <- limit in 1..100,
         true <- valid_selector?(args),
         {:ok, [{mod, _}]} <- modules(args) do
      ModuleCode.run(mod, args["function"], args["arity"], limit)
    else
      false -> {:error, "Expected a loaded module, optional function and arity, and limit 1..100"}
      error -> error
    end
  end

  defp module_code(_), do: {:error, "Expected a loaded module name"}

  defp valid_selector?(%{"function" => f} = args) do
    is_binary(f) and byte_size(f) in 1..1024 and Map.get(args, "arity", 0) in 0..255
  end

  defp valid_selector?(args), do: not Map.has_key?(args, "arity")

  defp run(kind, args) when is_map(args) do
    keys = if kind == :stale, do: ~w(module pid limit), else: ~w(module limit)
    limit = Map.get(args, "limit", 20)

    with true <- Map.keys(args) -- keys == [],
         true <- is_integer(limit) and limit in 1..100,
         {:ok, pid} <- pid(args),
         {:ok, modules} <- modules(args) do
      case kind do
        :stale -> RuntimeCode.stale(modules, pid, limit, Map.has_key?(args, "module"))
        :native -> RuntimeCode.native(modules, limit)
      end
      |> Jason.encode()
    else
      false -> {:error, "Invalid arguments or limit outside 1..100"}
      error -> error
    end
  end

  defp run(_, _), do: {:error, "Expected an object"}
  defp pid(%{"pid" => value}), do: Runtime.live_local_pid(value)
  defp pid(_), do: {:ok, nil}

  defp modules(%{"module" => name}) when is_binary(name) and byte_size(name) in 1..1024 do
    case Enum.filter(:code.all_loaded(), fn {m, _} -> name in [Atom.to_string(m), inspect(m)] end) do
      [entry] -> {:ok, [entry]}
      [] -> {:error, "Module is not loaded"}
      _ -> {:error, "Ambiguous module name, use the fully qualified name"}
    end
  end

  defp modules(%{"module" => _}), do: {:error, "Expected a loaded module name"}
  defp modules(_), do: {:ok, Enum.sort(:code.all_loaded())}
end
