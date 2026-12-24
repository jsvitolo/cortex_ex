defmodule CortexEx.MCP.Tools.Benchmark do
  @moduledoc false
  alias CortexEx.Diagnostics.Benchmark

  def tools do
    case targets() do
      targets when map_size(targets) > 0 ->
        selector = %{type: "string", enum: Enum.sort(Map.keys(targets))}

        [
          %{
            name: "benchmark",
            access: :intrusive,
            requires_write: true,
            description:
              "Compare two approved zero-arity functions in test mode. Requires write and intrusive access. Reports elapsed time, reductions and strict result equality.",
            inputSchema: %{
              type: "object",
              additionalProperties: false,
              required: ["baseline", "candidate"],
              properties: %{
                baseline: selector,
                candidate: selector,
                iterations: %{type: "integer", minimum: 1, maximum: 1000, default: 100},
                warmup: %{type: "integer", minimum: 0, maximum: 100, default: 10},
                timeout_ms: %{type: "integer", minimum: 1, maximum: 5000, default: 1000}
              }
            },
            callback: &run/1
          }
        ]

      _ ->
        []
    end
  end

  # Dependencies are often compiled in :prod even in a host's test build.
  # Require a running Mix test environment instead of trusting request data.
  defp targets do
    with true <- function_exported?(Mix, :env, 0) and Mix.env() == :test,
         config when is_map(config) <- Application.get_env(:cortex_ex, :benchmark) do
      for {id, {mod, fun}} <- config,
          is_binary(id) and byte_size(id) in 1..64,
          is_atom(mod) and is_atom(fun),
          into: %{},
          do: {id, {mod, fun}}
    else
      _ -> %{}
    end
  rescue
    ArgumentError -> %{}
  end

  defp run(%{"baseline" => baseline, "candidate" => candidate} = args) do
    targets = targets()
    iterations = Map.get(args, "iterations", 100)
    warmup = Map.get(args, "warmup", 10)
    timeout = Map.get(args, "timeout_ms", 1000)

    with true <- Map.keys(args) -- ~w(baseline candidate iterations warmup timeout_ms) == [],
         true <- iterations in 1..1000 and warmup in 0..100 and timeout in 1..5000,
         {:ok, left} <- Map.fetch(targets, baseline),
         {:ok, right} <- Map.fetch(targets, candidate),
         {:ok, report} <- Benchmark.compare(left, right, iterations, warmup, timeout) do
      Jason.encode(report)
    else
      {:error, _} = error -> error
      _ -> {:error, "Expected approved targets and valid benchmark limits"}
    end
  end

  defp run(_), do: {:error, "Expected baseline and candidate IDs"}
end
