defmodule CortexEx.Diagnostics.BinaryRefs do
  @moduledoc false

  # Process.info/2 returns all binary metadata in one call. Run only in the
  # heap-limited inspection worker, never on the recorder or the MCP handler.
  @per_process 1024
  @budget 6000
  @pid_limit 500

  def scan(target, duration) do
    deadline = System.monotonic_time(:millisecond) + duration

    case candidates(target) do
      {:error, _} = error -> error
      {population, pids} -> scan_pids(population, pids, deadline, target)
    end
  end

  @doc false
  def scan_pids(population, pids, deadline, target) do
    initial = %{
      target: target,
      seen: MapSet.new(),
      unique_bytes: 0,
      rows: [],
      skipped: 0,
      checked: 0,
      truncated_pids: 0,
      remaining: @budget
    }

    result =
      Enum.reduce_while(pids, initial, fn pid, acc ->
        if acc.remaining == 0 or System.monotonic_time(:millisecond) >= deadline do
          {:halt, acc}
        else
          case Process.info(pid, :binary) do
            nil -> {:cont, %{acc | skipped: acc.skipped + 1}}
            {:binary, refs} -> {:cont, add(acc, pid, refs)}
          end
        end
      end)

    if target && result.skipped > 0 do
      {:error, "Process exited during binary inspection"}
    else
      rows = Enum.sort_by(result.rows, & &1.referenced_bytes, :desc)

      {:ok,
       %{
         unique_bytes: result.unique_bytes,
         unique_binaries: MapSet.size(result.seen),
         processes: Enum.take(rows, 10),
         coverage: %{
           eligible: population,
           inspected: result.checked,
           exited: result.skipped,
           partial: result.checked < population or result.truncated_pids > 0,
           truncated_pids: result.truncated_pids,
           omitted_rows: max(0, length(rows) - 10)
         },
         interpretation:
           "Referenced allocations may be shared or awaiting GC. Compare over time. For long-lived slices of large binaries, evaluate :binary.copy/1."
       }}
    end
  end

  defp candidates(pid) when is_pid(pid), do: {1, [pid]}

  defp candidates(nil) do
    population = :erlang.system_info(:process_count) - 1

    if population > 50_000 do
      {:error, "Specify one local PID for nodes over 50,000 processes"}
    else
      pids = List.delete(Process.list(), self())
      {length(pids), Enum.take_random(pids, @pid_limit)}
    end
  end

  defp add(acc, pid, refs) do
    limit = min(@per_process, acc.remaining)
    {entries, rest} = Enum.split(refs, limit)
    # Never expose addresses. The same allocation can have several references
    # in one process and appear again in another process.
    local =
      Enum.reduce(entries, %{}, fn {id, size, refcount}, bins ->
        Map.update(bins, id, {size, refcount, 1}, fn {_, _, n} -> {size, refcount, n + 1} end)
      end)

    {seen, extra, total, shared, largest} =
      Enum.reduce(local, {acc.seen, 0, 0, 0, 0}, fn {id, {size, count, own}},
                                                    {seen, extra, total, shared, largest} ->
        extra = if MapSet.member?(seen, id), do: extra, else: extra + size
        shared = if count > own, do: shared + size, else: shared
        {MapSet.put(seen, id), extra, total + size, shared, max(largest, size)}
      end)

    row = %{
      pid: inspect(pid),
      referenced_bytes: total,
      largest_bytes: largest,
      unique_binaries: map_size(local),
      references: length(entries),
      truncated: rest != [],
      possibly_shared_bytes: shared,
      apparently_exclusive_bytes: if(rest == [], do: total - shared)
    }

    rows = if total == 0 and pid != acc.target, do: acc.rows, else: [row | acc.rows]

    %{
      acc
      | seen: seen,
        unique_bytes: acc.unique_bytes + extra,
        rows: rows,
        checked: acc.checked + 1,
        remaining: acc.remaining - length(entries),
        truncated_pids: acc.truncated_pids + if(rest == [], do: 0, else: 1)
    }
  end
end
