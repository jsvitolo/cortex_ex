defmodule CortexEx.Diagnostics.Allocators do
  @moduledoc false
  # Multiblock carriers that the allocators reserved from the OS against the
  # blocks actually in use inside them. A wide gap is fragmentation: memory the
  # node holds but cannot hand back.

  def collect do
    sections =
      for allocator <- :erlang.system_info(:alloc_util_allocators),
          instances = :erlang.system_info({:allocator, allocator}),
          is_list(instances),
          {:instance, _, info} <- instances,
          key <- [:mbcs, :mbcs_pool],
          {^key, section} <- [List.keyfind(info, key, 0)],
          do: section

    %{
      carriers_bytes: sections |> Enum.map(&current(&1, :carriers_size)) |> Enum.sum(),
      used_bytes: sections |> Enum.map(&blocks/1) |> Enum.sum()
    }
  rescue
    _ -> nil
  end

  # OTP 23 and later report block sizes per allocation type; older releases as :blocks_size.
  defp blocks(section) do
    case List.keyfind(section, :blocks, 0) do
      {:blocks, types} when is_list(types) ->
        for {_type, stats} <- types, is_list(stats), reduce: 0 do
          sum -> sum + current(stats, :size)
        end

      _ ->
        current(section, :blocks_size)
    end
  end

  defp current(list, key) do
    case List.keyfind(list, key, 0) do
      tuple when is_tuple(tuple) and tuple_size(tuple) >= 2 and is_integer(elem(tuple, 1)) ->
        elem(tuple, 1)

      _ ->
        0
    end
  end
end
