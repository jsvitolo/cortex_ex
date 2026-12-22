defmodule CortexEx.MemoryDiagnosticsTest do
  use ExUnit.Case
  alias CortexEx.Diagnostics.{BinaryRefs, Memory}
  alias CortexEx.MCP.Tools
  alias CortexEx.Recorder.Trends

  @reader {:member, %{intrusive: false, read_data: false, write: false}}
  @tools ~w(binary_leak memory_breakdown heap_growth gc_pressure native_memory)
  @mib 1024 * 1024

  defp call(name, args \\ %{}) do
    assert {:ok, json} = Tools.call(name, args, @reader)
    Jason.decode!(json)
  end

  defp hold(value) do
    parent = self()

    pid =
      spawn(fn ->
        receive do
          {:hold, term} ->
            send(parent, :ready)

            receive do
              :read -> send(parent, term)
            end
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    send(pid, {:hold, value})
    assert_receive :ready
    pid
  end

  test "all five tools are passive and reject unknown options even for admins" do
    names = Enum.map(Tools.list_for(@reader), & &1.name)

    for tool <- @tools do
      assert tool in names
      assert {:error, _} = Tools.call(tool, %{"force_gc" => true}, :admin)
      assert {:error, _} = Tools.call(tool, nil, @reader)
    end

    for pid <- ["all", nil, 42, "#PID<bad>"] do
      assert {:error, _} = Tools.call("binary_leak", %{"pid" => pid}, @reader)
    end

    assert %{"coverage" => %{"inspected" => n}} = call("binary_leak")
    assert n > 0 and n <= 500
  end

  test "a slice pins its backing allocation while an explicit copy holds only its own bytes" do
    big = :binary.copy("private-data", @mib)
    part = binary_part(big, 1, 1024)
    pinned = hold(part)
    copied = hold(:binary.copy(part))
    assert {:ok, json} = Tools.call("binary_leak", %{"pid" => inspect(pinned)}, @reader)
    refute json =~ "private-data"
    assert %{"unique_bytes" => bytes, "coverage" => %{"partial" => false}} = Jason.decode!(json)
    assert bytes == byte_size(big)
    assert call("binary_leak", %{"pid" => inspect(copied)})["unique_bytes"] == 1024
  end

  test "duplicate references and two PIDs do not inflate total referenced bytes" do
    b = :binary.copy("x", @mib)
    p = hold({b, b})
    q = hold(b)

    assert {:ok, result} =
             BinaryRefs.scan_pids(2, [p, q], System.monotonic_time(:millisecond) + 500, nil)

    assert result.unique_bytes == @mib
    assert result.unique_binaries == 1
    assert length(result.processes) == 2

    assert Enum.all?(
             result.processes,
             &(&1.referenced_bytes == @mib and &1.possibly_shared_bytes == @mib)
           )

    assert Enum.any?(result.processes, &(&1.references == 2))
  end

  test "binary coverage signals truncation and dead targets" do
    pid = hold(for n <- 1..1100, do: :binary.copy(<<n::16>>, 128))
    report = call("binary_leak", %{"pid" => inspect(pid)})
    assert report["coverage"]["partial"]
    assert report["coverage"]["truncated_pids"] == 1
    assert hd(report["processes"])["references"] == 1024
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert {:error, _} = Tools.call("binary_leak", %{"pid" => inspect(pid)}, @reader)
  end

  test "breakdown avoids double counting system categories, native RSS has provenance" do
    report = call("memory_breakdown")
    assert Enum.sum(Map.values(report["categories_bytes"])) == report["total_bytes"]
    assert Memory.linux_rss("Name:\tbeam\nVmRSS:\t 1234 kB\n") == 1234 * 1024
    assert Memory.linux_rss("VmSize: 100 kB") == nil
    os = call("native_memory")

    if os["rss_bytes"] do
      assert os["source"] in ["ps:rss", "/proc/self/status:VmRSS"]
      assert os["rss_minus_beam_bytes"] == os["rss_bytes"] - os["beam_bytes"]
    else
      assert is_nil(os["rss_minus_beam_bytes"])
    end
  end

  test "GC rates use actual elapsed time and tolerate counter resets" do
    first = %{at: 100, collections: 100, reclaimed_bytes: 200}
    last = %{at: 600, collections: 104, reclaimed_bytes: 300}

    assert %{collections_per_second: 8.0, reclaimed_bytes_per_second: 200} =
             Memory.gc_delta(first, last)

    assert is_nil(Memory.gc_delta(first, first))
    assert is_nil(Memory.gc_delta(first, %{last | collections: 0}))
    assert call("gc_pressure")["elapsed_ms"] >= 250
  end

  test "diagnose uses the existing sampling interval without forcing GC in quick mode" do
    CortexEx.Diagnostics.Cache.clear()
    quick = call("diagnose", %{"quick" => true})
    assert quick["memory"]["breakdown"]["total_bytes"] == quick["vm"]["memory_bytes"]["total"]
    assert quick["memory"]["native"]["beam_bytes"] == quick["vm"]["memory_bytes"]["total"]
    assert is_nil(quick["memory"]["gc_pressure"])
    assert call("diagnose")["memory"]["gc_pressure"]["elapsed_ms"] >= 250
  end

  test "sustained heap, binary and RSS growth require continuity" do
    samples =
      for i <- 1..4 do
        %{
          id: i,
          metrics: %{binary_bytes: i * 5 * @mib, rss_minus_beam_bytes: i * 12 * @mib},
          top_heaps: [%{pid: "worker", heap_bytes: i * @mib}],
          top_processes: [],
          ets_tables: [],
          postgrex: %{pools: []}
        }
      end

    assert Enum.map(Trends.detect(samples), & &1.type) == [
             :binary_growth,
             :rss_gap_growth,
             :heap_growth
           ]

    report = Memory.attach_signals(%{memory: %{}, history: %{trends: Trends.detect(samples)}}, 2)

    assert [%{type: :binary_growth, next_step: step}, %{type: :rss_gap_growth}] =
             report.memory.signals

    assert step =~ "binary_leak"

    broken =
      List.update_at(samples, 1, fn s ->
        %{
          s
          | top_heaps: [%{pid: "other", heap_bytes: 2 * @mib}],
            metrics: %{binary_bytes: 0, rss_minus_beam_bytes: nil}
        }
      end)

    assert Trends.detect(broken) == []
  end
end
