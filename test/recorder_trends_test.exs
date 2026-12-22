defmodule CortexEx.RecorderTrendsTest do
  use ExUnit.Case, async: true

  alias CortexEx.Recorder.Trends

  @mib 1024 * 1024

  defp samples do
    for n <- 1..4 do
      %{
        id: n,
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
end
