defmodule CortexEx.Diagnostics.EtsAnalysis do
  @moduledoc false

  @max_bytes 1_048_576
  @timeout_ms 250
  @heap %{size: 500_000, kill: true, error_logger: false, include_shared_binaries: true}
  @word :erlang.system_info(:wordsize)
  @all [{:_, [], [:"$_"]}]

  def run(_, %{protection: :private}, _, _),
    do: {:error, "Private ETS table. Only metadata is available."}

  def run(id, meta, limit, keys)
      when is_reference(id) and limit in 1..1000 and is_boolean(keys) do
    case :global.trans(
           {__MODULE__, self()},
           fn -> bounded(id, meta, limit, keys) end,
           [node()],
           0
         ) do
      :aborted -> {:error, "An ETS analysis is already running"}
      result -> result
    end
  end

  # Keep raw terms inside the worker. The monitor carries only the final summary.
  defp bounded(id, meta, limit, keys) do
    {worker, ref} =
      :erlang.spawn_opt(
        fn ->
          Process.flag(:sensitive, true)

          result =
            try do
              analyze(id, meta, limit, keys)
            rescue
              ArgumentError -> {:error, "ETS table disappeared or became inaccessible"}
              _ -> {:error, "Could not measure ETS objects"}
            end

          exit({:analysis, result})
        end,
        [:monitor, {:max_heap_size, @heap}]
      )

    receive do
      {:DOWN, ^ref, :process, ^worker, {:analysis, result}} ->
        result

      {:DOWN, ^ref, :process, ^worker, _} ->
        {:error, "ETS analysis interrupted or heap budget exceeded"}
    after
      @timeout_ms + 100 ->
        Process.exit(worker, :kill)
        Process.demonitor(ref, [:flush])
        {:error, "ETS analysis timed out"}
    end
  end

  defp analyze(id, meta, limit, keys) do
    start = now()

    opts = %{
      deadline: start + @timeout_ms,
      limit: limit,
      index: meta.keypos - 1,
      bag: meta.type in [:bag, :duplicate_bag],
      keys: keys
    }

    state = %{count: 0, bytes: 0, sizes: [], frequencies: %{}}
    {stop, sample} = scan(:ets.select(id, @all, 1), opts, state)

    case :ets.info(id, :size) do
      :undefined ->
        {:error, "ETS table disappeared during analysis"}

      final_size ->
        n = sample.count
        complete = n == meta.size and n == final_size and stop in [:end_of_table, :limit]

        coverage = %{
          sampled: n,
          initial_size: meta.size,
          final_size: final_size,
          complete: complete,
          limit: limit,
          stop: if(complete, do: :end_of_table, else: stop),
          elapsed_ms: now() - start,
          estimated_bytes: sample.bytes,
          byte_limit: @max_bytes,
          fraction: if(meta.size > 0 and n <= meta.size, do: Float.round(n / meta.size, 4))
        }

        ranked = Enum.sort_by(sample.sizes, & &1.external_bytes, :desc)

        result = %{
          table: meta,
          coverage: coverage,
          largest: Enum.take(ranked, 10),
          external_bytes: stats(ranked, :external_bytes),
          flat_heap_bytes: stats(ranked, :flat_heap_bytes)
        }

        {:ok,
         if(opts.bag, do: Map.put(result, :bag, bag(sample.frequencies, keys)), else: result)}
    end
  end

  # One object per continuation also bounds duplicate_bag scans. A lookup by
  # key could copy every object for a single hot key in one call.
  defp scan(:"$end_of_table", _, state), do: {:end_of_table, state}

  defp scan({[row], next}, opts, state) do
    bytes = :erlang.external_size(row)

    cond do
      now() >= opts.deadline ->
        {:timeout, state}

      bytes + state.bytes > @max_bytes ->
        {:byte_limit, state}

      true ->
        key = elem(row, opts.index)
        entry = %{external_bytes: bytes, flat_heap_bytes: :erts_debug.flat_size(row) * @word}
        entry = with_key(entry, key, opts.keys)

        frequencies =
          if opts.bag,
            do: Map.update(state.frequencies, key, 1, &(&1 + 1)),
            else: state.frequencies

        updated = %{
          state
          | count: state.count + 1,
            bytes: state.bytes + bytes,
            sizes: [entry | state.sizes],
            frequencies: frequencies
        }

        cond do
          next == :"$end_of_table" -> {:end_of_table, updated}
          updated.count == opts.limit -> {:limit, updated}
          now() >= opts.deadline -> {:timeout, updated}
          true -> scan(:ets.select(next), opts, updated)
        end
    end
  end

  defp stats([], _), do: %{mean: nil, max: nil, p50: nil, p95: nil}

  defp stats(rows, key) do
    values = rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sort()
    n = length(values)

    %{
      mean: Float.round(Enum.sum(values) / n, 2),
      max: List.last(values),
      p50: Enum.at(values, ceil(n * 0.5) - 1),
      p95: Enum.at(values, ceil(n * 0.95) - 1)
    }
  end

  defp bag(frequencies, keys) do
    top =
      frequencies
      |> Enum.sort_by(fn {_, count} -> count end, :desc)
      |> Enum.take(10)
      |> Enum.map(fn {key, count} -> with_key(%{count: count}, key, keys) end)

    %{distinct_keys: map_size(frequencies), top_keys: top}
  end

  defp with_key(entry, _, false), do: entry

  # Keep atom and binary keys distinguishable without invoking custom Inspect code.
  defp with_key(entry, key, true) when is_atom(key),
    do: text_key(entry, Atom.to_string(key), :atom)

  defp with_key(entry, key, true) when is_binary(key), do: text_key(entry, key, :binary)

  defp with_key(entry, key, true) when key in -9_007_199_254_740_991..9_007_199_254_740_991,
    do: Map.merge(entry, %{key: key, key_type: :integer})

  defp with_key(entry, _, true), do: Map.put(entry, :key, "[OMITTED]")

  defp text_key(entry, text, type) do
    if byte_size(text) <= 80 and String.valid?(text) and String.printable?(text) do
      Map.merge(entry, %{key: text, key_type: type})
    else
      Map.put(entry, :key, "[OMITTED]")
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
