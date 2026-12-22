defmodule CortexEx.RecorderPoolHistoryTest do
  use ExUnit.Case, async: true

  alias CortexEx.Recorder.PoolHistory

  @pool %{name: "Shop.Repo", partition: 0, pid: "first", ready: 0, waiting: 2}
  @other %{@pool | name: "Shop.Other", pid: "other", waiting: 300}
  @second %{@pool | partition: 1, pid: "second"}

  defp history do
    rows = [
      @pool,
      %{@pool | waiting: 5},
      %{name: "Shop.Repo", partition: 0, status: :unavailable},
      %{@pool | pid: "restarted", ready: 1, waiting: 0}
    ]

    samples =
      for {row, id} <- Enum.with_index(rows, 1) do
        %{
          id: id,
          at: DateTime.add(~U[2026-01-01 12:00:00Z], id),
          metrics: %{http_p95_ms: id * 100},
          postgrex: %{pools: [row, @second, @other], omitted: 0},
          trends: [@second, @other, %{type: :memory_growth}]
        }
      end

    %{
      running: false,
      samples: samples,
      trend: %{pool_deltas: [@second, @other], trends: [@second, @other]}
    }
  end

  test "keeps gaps and separates restarts, using the p95 from the peak queue sample" do
    result = PoolHistory.filter(history(), "Shop.Repo", 0)
    assert [first, restarted] = result.pool_summary

    assert %{
             pid: "first",
             measured_samples: 2,
             saturated_samples: 2,
             peak_waiting: 5,
             peak_sample_id: 2,
             http_p95_ms_at_peak: 200
           } = first

    assert %{pid: "restarted", measured_samples: 1, saturated_samples: 0} = restarted
    assert [%{status: :unavailable}] = Enum.at(result.samples, 2).postgrex.pools
    assert result.trend.pool_deltas == []
    assert result.trend.trends == []
    refute Jason.encode!(result) =~ "Shop.Other"
  end

  test "repo-only selection includes all partitions and excludes unrelated trends" do
    result = PoolHistory.filter(history(), "Shop.Repo", nil)
    assert Enum.map(result.pool_summary, & &1.partition) == [0, 0, 1]
    assert result.trend.pool_deltas == [@second]
    assert result.trend.trends == [@second]
    assert Enum.all?(result.samples, &(length(&1.postgrex.pools) == 2))
  end

  test "missing repo keeps timestamps without inventing measurements" do
    result = PoolHistory.filter(history(), "Unknown", nil)
    assert result.pool_summary == []
    assert length(result.samples) == 4
    assert Enum.all?(result.samples, &(&1.postgrex.pools == []))
  end
end
