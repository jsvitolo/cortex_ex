defmodule CortexEx.Diagnostics.Memory do
  @moduledoc false

  @word :erlang.system_info(:wordsize)

  def breakdown(memory) do
    # System already includes binaries, ETS, code and atoms.
    categories = Map.take(memory, [:processes, :binary, :ets, :atom, :code])
    rest = memory.total - Enum.sum(Map.values(categories))

    %{
      total_bytes: memory.total,
      categories_bytes: Map.put(categories, :other_system, rest),
      process_used_bytes: memory.processes_used,
      atom_used_bytes: memory.atom_used
    }
  end

  def gc_snapshot do
    {collections, words, _} = :erlang.statistics(:garbage_collection)

    %{
      collections: collections,
      reclaimed_bytes: words * @word,
      at: System.monotonic_time(:millisecond)
    }
  end

  def gc_delta(nil, _), do: nil

  def gc_delta(first, last) do
    elapsed = last.at - first.at
    collections = last.collections - first.collections
    bytes = last.reclaimed_bytes - first.reclaimed_bytes

    if elapsed > 0 and collections >= 0 and bytes >= 0 do
      %{
        elapsed_ms: elapsed,
        collections: collections,
        reclaimed_bytes: bytes,
        collections_per_second: Float.round(collections * 1000 / elapsed, 2),
        reclaimed_bytes_per_second: div(bytes * 1000, elapsed)
      }
    end
  end

  def gc_pressure do
    start = gc_snapshot()
    Process.sleep(250)
    gc_delta(start, gc_snapshot())
  end

  def native(total) do
    {source, rss} = rss(:os.type())

    %{
      source: source,
      rss_bytes: rss,
      beam_bytes: total,
      rss_minus_beam_bytes: if(rss, do: rss - total),
      interpretation:
        "RSS and BEAM allocations measure different things. A gap alone does not prove a native leak."
    }
  end

  defp rss({:unix, :linux}) do
    bytes =
      case File.read("/proc/self/status") do
        {:ok, text} -> linux_rss(text)
        _ -> nil
      end

    {"/proc/self/status:VmRSS", bytes}
  end

  defp rss({:unix, :darwin}), do: {"ps:rss", darwin_rss()}
  defp rss(_), do: {nil, nil}

  @doc false
  def linux_rss(text) do
    case Regex.run(~r/^VmRSS:\s+(\d+)\s+kB$/m, text) do
      [_, kb] -> String.to_integer(kb) * 1024
      _ -> nil
    end
  end

  # Keep port messages and failures out of the recorder. Fixed executable and
  # arguments only. No shell and no input from the MCP caller.
  defp darwin_rss do
    task =
      Task.async(fn ->
        try do
          case System.cmd("/bin/ps", ["-o", "rss=", "-p", System.pid()], stderr_to_stdout: true) do
            {out, 0} ->
              case Integer.parse(String.trim(out)) do
                {kb, ""} when kb > 0 -> kb * 1024
                _ -> nil
              end

            _ ->
              nil
          end
        rescue
          _ -> nil
        end
      end)

    case Task.yield(task, 100) || Task.shutdown(task, :brutal_kill) do
      {:ok, bytes} -> bytes
      _ -> nil
    end
  end

  @steps %{
    heap_growth:
      "Check the PID in heap_growth and process_info. Compare heap size after normal GC cycles.",
    binary_growth:
      "Use binary_leak to find large referenced allocations, then repeat for one PID.",
    rss_gap_growth:
      "Compare native_memory with allocator usage and OS metrics over the same interval.",
    ets_growth: "Compare table size and owner in ets_tables and verify the expiration policy.",
    memory_growth:
      "Compare memory_breakdown categories and retained snapshots under similar load."
  }

  # History is refreshed outside the shared BEAM cache. Link each hypothesis
  # to its observed window instead of declaring a leak from a single snapshot.
  def attach_signals(%{memory: memory} = report, limit) do
    signals =
      for trend <- get_in(report, [:history, :trends]) || [],
          step = @steps[trend.type],
          step != nil do
        trend
        |> Map.take([:type, :pid, :id, :name, :from_id, :to_id, :delta])
        |> Map.put(:next_step, step)
      end

    Map.put(report, :memory, Map.put(memory, :signals, Enum.take(signals, limit)))
  end

  def attach_signals(report, _), do: report

  def top_heaps(counters, limit) do
    counters
    |> Enum.sort_by(fn {pid, info} -> {-info.heap_words, pid} end)
    |> Enum.take(limit)
    |> Enum.map(fn {pid, info} ->
      %{pid: inspect(pid), heap_bytes: info.heap_words * @word, memory_bytes: info.memory}
    end)
  end
end
