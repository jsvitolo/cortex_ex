defmodule CortexEx.RecorderTrendsTest do
  use ExUnit.Case, async: true

  alias CortexEx.Recorder.Trends

  @mib 1024 * 1024

  defp samples do
    for n <- 1..4 do
      %{
        id: n,
        at: DateTime.add(~U[2026-01-01 12:00:00Z], n * 10),
        postgrex: %{pools: []},
        metrics: %{memory_bytes: (100 + 5 * n) * @mib, http_p95_ms: 100 + 20 * n},
        top_processes: [%{pid: "worker", message_queue_len: 50 * n}],
        ets_tables: [%{id: "tid", name: "cache", size: 10 * n, memory_bytes: n * @mib}]
      }
    end
  end

  test "four successive increases identify the affected PID, table and metrics" do
    assert [] = Trends.detect(Enum.take(samples(), 3))

    assert [
             %{type: :memory_growth, delta: bytes},
             %{type: :http_latency_growth, values: [120, 140, 160, 180]},
             %{type: :mailbox_growth, pid: "worker", delta: 150},
             %{type: :ets_growth, name: "cache", id: "tid", from_id: 1, to_id: 4}
           ] = Trends.detect(samples())

    assert bytes == 15 * @mib
  end

  test "spikes, tiny increases, missing values and different PIDs do not trigger alerts" do
    samples =
      for s <- samples() do
        s
        |> put_in([:metrics, :memory_bytes], 100_000_000 + s.id)
        |> put_in([:metrics, :http_p95_ms], if(s.id == 3, do: nil, else: 50 * s.id))
        |> Map.put(:top_processes, [%{pid: inspect(s.id), message_queue_len: 50 * s.id}])
      end

    samples = List.update_at(samples, 2, &Map.put(&1, :ets_tables, []))
    assert [] = Trends.detect(samples)
    a = hd(samples())
    b = List.last(samples())
    assert [] = Trends.detect([a, b, a, b])
  end

  test "a recreated named table has no delta or trend across generations" do
    first = hd(samples())
    last = List.last(samples())
    assert [%{size_delta: 30, memory_bytes_delta: delta}] = Trends.table_deltas(first, last)
    assert delta == 3 * @mib
    changed = %{last | ets_tables: [%{hd(last.ets_tables) | id: "new"}]}
    assert [] = Trends.table_deltas(first, changed)

    refute Enum.any?(
             Trends.detect(List.replace_at(samples(), 3, changed)),
             &(&1.type == :ets_growth)
           )
  end

  defp with_pool(values) do
    for {s, waiting} <- Enum.zip(samples(), values) do
      pool = %{
        pid: "pool-a",
        name: "Test.Repo",
        partition: 1,
        ready: if(waiting == 0, do: 2, else: 0),
        waiting: waiting
      }

      put_in(s, [:postgrex, :pools], [pool])
    end
  end

  test "pool saturation and rising checkout queues are independent signals" do
    full = with_pool([2, 2, 1, 2])

    assert Enum.any?(
             Trends.detect(full),
             &(&1.type == :pool_saturation and &1.observed_ms == 30_000)
           )

    refute Enum.any?(Trends.detect(full), &(&1.type == :pool_queue_growth))
    rising = with_pool([0, 1, 2, 3])

    assert Enum.any?(
             Trends.detect(rising),
             &(&1.type == :pool_queue_growth and &1.values == [0, 1, 2, 3])
           )

    refute Enum.any?(Trends.detect(rising), &(&1.type == :pool_saturation))

    assert [%{ready_delta: -2, waiting_delta: 3, partition: 1}] =
             Trends.pool_deltas(hd(rising), List.last(rising))
  end

  test "pool restart, missing metrics and transient pressure break the series" do
    for replacement <- [
          [],
          [%{status: :unavailable}],
          [%{pid: "pool-b", ready: 0, waiting: 2}],
          [%{pid: "pool-a", ready: 0, waiting: 0}]
        ] do
      series =
        List.update_at(with_pool([1, 2, 3, 4]), 1, &put_in(&1, [:postgrex, :pools], replacement))

      refute Enum.any?(
               Trends.detect(series),
               &(&1.type in [:pool_queue_growth, :pool_saturation])
             )
    end
  end
end
