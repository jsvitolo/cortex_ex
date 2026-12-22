defmodule CortexEx.RuntimeInspection.Observer do
  @moduledoc false
  @compile {:no_warn_undefined, :telemetry}

  # A separate owner survives even a heap-limit kill of the inspection worker.
  # Wait for it to detach before returning or taking the final inventory.
  def run(module, events, callback, config, duration, fun) do
    worker = self()
    id = {module, make_ref()}

    {owner, mon} =
      spawn_monitor(fn ->
        ref = Process.monitor(worker)

        try do
          :ok =
            :telemetry.attach_many(id, events, callback, config)

          send(worker, {id, :ready})

          receive do
            {^id, :stop} -> :ok
            {:DOWN, ^ref, :process, ^worker, _} -> :ok
          after
            duration + 500 -> :ok
          end
        after
          :telemetry.detach(id)
        end
      end)

    receive do
      {^id, :ready} ->
        state =
          try do
            fun.()
          after
            send(owner, {id, :stop})
          end

        receive do
          {:DOWN, ^mon, :process, ^owner, :normal} -> {:ok, state}
          {:DOWN, ^mon, :process, ^owner, _} -> {:error, "Failed to detach Telemetry observer"}
        after
          300 -> {:error, "Telemetry observer cleanup timed out"}
        end

      {:DOWN, ^mon, :process, ^owner, _} ->
        {:error, "Could not attach Telemetry observer"}
    after
      300 -> {:error, "Telemetry observer startup timed out"}
    end
  end
end
