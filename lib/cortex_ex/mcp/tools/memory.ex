defmodule CortexEx.MCP.Tools.Memory do
  @moduledoc false

  alias CortexEx.{Recorder, RuntimeInspection}
  alias CortexEx.Diagnostics.{Allocators, Memory}
  alias CortexEx.MCP.Tools.Runtime

  def tools do
    [
      tool(
        "memory_breakdown",
        "BEAM allocation categories in bytes, including system overhead and allocator usage.",
        %{},
        fn _ ->
          :erlang.memory()
          |> Map.new()
          |> Memory.breakdown()
          |> Map.put(:allocators, Allocators.collect())
        end
      ),
      tool(
        "native_memory",
        "Compare OS resident memory with BEAM allocations. Returns null RSS when unavailable.",
        %{},
        fn _ ->
          Memory.native(:erlang.memory(:total))
        end
      ),
      tool(
        "gc_pressure",
        "Measure node GC frequency and reclaimed bytes over 250 ms without forcing GC. This does not measure pause times.",
        %{},
        fn _ ->
          Memory.gc_pressure()
        end
      ),
      tool(
        "heap_growth",
        "Show the latest top heaps and sustained PID growth from four consecutive Flight Recorder samples. Does not start recording.",
        %{},
        fn _ ->
          heap_growth()
        end
      ),
      tool(
        "binary_leak",
        "Inspect reference-counted binary metadata for one local PID or a bounded sample. No contents, addresses or forced GC. Shared allocations can appear in multiple rows.",
        %{
          pid: %{
            type: "string",
            description: "Optional live local PID from process_info or history"
          }
        },
        &binary_leak/1
      )
    ]
  end

  defp tool(name, description, properties, callback) do
    %{
      name: name,
      description: description,
      access: :read,
      inputSchema: %{type: "object", properties: properties, additionalProperties: false},
      callback: fn args ->
        if is_map(args) and Map.keys(args) -- Enum.map(Map.keys(properties), &to_string/1) == [] do
          case callback.(args) do
            {:error, _} = error -> error
            value -> Jason.encode(value)
          end
        else
          {:error, "Invalid arguments for #{name}"}
        end
      end
    }
  end

  defp binary_leak(args) do
    with {:ok, pid} <- target(args),
         {:ok, result} <- RuntimeInspection.run(pid, 500, :binary_leak),
         do: result
  end

  defp target(args) when map_size(args) == 0, do: {:ok, nil}

  defp target(%{"pid" => value}), do: Runtime.live_local_pid(value)

  defp heap_growth do
    GenServer.call(Recorder, :heap_growth, 500)
  catch
    :exit, _ -> {:error, "Recorder unavailable"}
  end
end
