defmodule CortexEx.Diagnostics.LiveView.AssignSizes do
  @moduledoc false
  @heap %{size: 2_000_000, kill: true, error_logger: false, include_shared_binaries: true}
  @max_keys 500

  def measure(pid, interval, limit) do
    with {:ok, first} <- snapshot(pid) do
      if interval do
        Process.sleep(interval)
        with {:ok, last} <- snapshot(pid), do: {:ok, summary(last, first, limit)}
      else
        {:ok, summary(first, nil, limit)}
      end
    end
  end

  # Keep socket state inside a monitored, heap-limited process. Only return
  # atom keys and numeric sizes. Dynamic keys contribute to the total only.
  defp snapshot(pid) do
    {worker, ref} =
      :erlang.spawn_opt(
        fn ->
          Process.flag(:sensitive, true)

          result =
            try do
              case :sys.get_state(pid, 150) do
                %{socket: %{__struct__: Phoenix.LiveView.Socket, assigns: assigns}}
                when is_map(assigns) and map_size(assigns) <= @max_keys ->
                  data = Map.delete(assigns, :__changed__)

                  sizes =
                    for {key, value} <- data,
                        is_atom(key),
                        into: %{},
                        do: {key, :erlang.external_size(value)}

                  {:ok,
                   %{sizes: sizes, bytes: :erlang.external_size(data), count: map_size(data)}}

                _ ->
                  {:error, "Unsupported LiveView state or too many assigns"}
              end
            catch
              _, _ -> {:error, "LiveView state unavailable"}
            end

          exit({:summary, result})
        end,
        [:monitor, {:max_heap_size, @heap}]
      )

    receive do
      {:DOWN, ^ref, :process, ^worker, {:summary, result}} ->
        result

      {:DOWN, ^ref, :process, ^worker, _} ->
        {:error, "LiveView size analysis interrupted or heap limit exceeded"}
    after
      300 ->
        Process.exit(worker, :kill)
        Process.demonitor(ref, [:flush])
        {:error, "LiveView size analysis timed out"}
    end
  end

  defp summary(current, previous, limit) do
    rows =
      for {key, bytes} <- current.sizes do
        %{
          key: Atom.to_string(key),
          external_bytes: bytes,
          delta_bytes: if(previous, do: bytes - Map.get(previous.sizes, key, 0))
        }
      end

    %{
      count: current.count,
      external_bytes: current.bytes,
      delta_bytes: if(previous, do: current.bytes - previous.bytes),
      largest: rows |> Enum.sort_by(& &1.external_bytes, :desc) |> Enum.take(limit)
    }
  end
end
