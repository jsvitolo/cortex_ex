defmodule CortexEx.Recorder.PoolHistory do
  @moduledoc false

  # Keep the original time axis even if the pool disappeared or a scan missed it.
  def filter(history, repo, partition) do
    matches = fn item ->
      item[:name] == repo and Map.has_key?(item, :partition) and
        (is_nil(partition) or item.partition == partition)
    end

    samples =
      for sample <- history.samples do
        pools = Enum.filter(sample.postgrex.pools, matches)

        %{
          id: sample.id,
          at: sample.at,
          metrics: Map.take(sample.metrics, [:http_p95_ms]),
          postgrex: %{sample.postgrex | pools: pools},
          trends: Enum.filter(sample.trends, matches)
        }
      end

    trend =
      if history.trend do
        history.trend
        |> Map.take([:from_id, :to_id, :from, :to, :pool_deltas, :trends])
        |> Map.update!(:pool_deltas, &Enum.filter(&1, matches))
        |> Map.update!(:trends, &Enum.filter(&1, matches))
      end

    %{history | samples: samples, trend: trend}
    |> Map.put(:pool_summary, summarize(samples))
  end

  defp summarize(samples) do
    measurements =
      for sample <- samples,
          %{pid: _, ready: _, waiting: _} = pool <- sample.postgrex.pools,
          do: {pool, sample}

    measurements
    |> Enum.group_by(fn {pool, _} -> pool.pid end)
    |> Enum.map(fn {_, entries} ->
      {peak, sample} = Enum.max_by(entries, fn {pool, _} -> pool.waiting end)

      %{
        name: peak.name,
        partition: peak.partition,
        pid: peak.pid,
        measured_samples: length(entries),
        saturated_samples: Enum.count(entries, fn {p, _} -> p.ready == 0 and p.waiting > 0 end),
        peak_waiting: peak.waiting,
        peak_sample_id: sample.id,
        peak_at: sample.at,
        http_p95_ms_at_peak: sample.metrics.http_p95_ms
      }
    end)
    |> Enum.sort_by(&{&1.partition, &1.peak_sample_id})
  end
end
