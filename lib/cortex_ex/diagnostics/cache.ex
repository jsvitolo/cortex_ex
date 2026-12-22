defmodule CortexEx.Diagnostics.Cache do
  @moduledoc false
  use Agent

  @ttl_ms 3_000

  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  def get(quick) do
    Agent.get(__MODULE__, fn entries ->
      case entries[quick] do
        {at, report} ->
          age = System.monotonic_time(:millisecond) - at
          if age < @ttl_ms, do: {:hit, report, age}, else: :miss

        nil ->
          :miss
      end
    end)
  end

  def put(quick, report) do
    Agent.update(__MODULE__, &Map.put(&1, quick, {System.monotonic_time(:millisecond), report}))
  end

  def clear, do: Agent.update(__MODULE__, fn _ -> %{} end)
end
