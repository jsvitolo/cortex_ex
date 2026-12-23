defmodule CortexEx.EtsAnalysisTest do
  use ExUnit.Case

  alias CortexEx.Diagnostics.{Ets, EtsAnalysis}
  alias CortexEx.MCP.Tools

  @reader {:member, %{write: false, read_data: false, intrusive: false}}
  @data {:member, %{write: false, read_data: true, intrusive: false}}

  defp query(tool, args, role \\ @data) do
    assert {:ok, result} = Tools.call(tool, args, role)
    Jason.decode!(result)
  end

  test "named table metadata is readable without data access or heir data" do
    heir = spawn_link(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(heir, :kill) end)
    t = :ets.new(:ets_metadata_test, [:named_table, :compressed, {:heir, heir, "secret"}])
    :ets.insert(t, {1, "private value"})
    args = %{"table" => Atom.to_string(t)}
    meta = query("ets_table", args, @reader)
    assert meta["owner"] == inspect(self())
    assert meta["heir"] == inspect(heir)
    assert meta["compressed"] and meta["named_table"]
    assert meta["protection"] == "protected"
    assert meta["memory_bytes"] == :ets.info(t, :memory) * :erlang.system_info(:wordsize)
    assert meta["allocated_bytes_per_object"] == meta["memory_bytes"]
    refute inspect(meta) =~ ~r/secret|private value/
    assert query("ets_table", %{"table" => meta["id"]}) == meta
    assert {:error, {:forbidden, :read_data}} = Tools.call("ets_analysis", args, @reader)
    refute Enum.any?(Tools.list_for(@reader), &(&1.name == "ets_analysis"))
  end

  test "unnamed private tables support discovery and metadata only" do
    id = inspect(:ets.new(:private_test, [:private]))
    assert Enum.any?(query("ets_tables", %{}, @reader), &(&1["id"] == id))
    args = %{"table" => id}

    assert %{"protection" => "private", "named_table" => false} =
             query("ets_table", args, @reader)

    assert {:error, "Private ETS" <> _} = Tools.call("ets_analysis", args, :admin)
  end

  test "empty tables have no sample statistics" do
    t = :ets.new(:empty, [])
    report = query("ets_analysis", %{"table" => inspect(t)})
    assert report["coverage"]["complete"]
    assert report["coverage"]["sampled"] == 0
    assert report["external_bytes"]["mean"] == nil
    assert report["table"]["allocated_bytes_per_object"] == nil
  end

  test "large ordered set reports sample sizes and hides keys" do
    t = :ets.new(:large, [:ordered_set])
    for i <- 1..5000, do: :ets.insert(t, {i, "secret"})
    report = query("ets_analysis", %{"table" => inspect(t)})

    assert %{"stop" => "limit", "sampled" => 200, "fraction" => 0.04, "complete" => false} =
             report["coverage"]

    bytes = :erlang.external_size({1, "secret"})

    assert report["external_bytes"] == %{
             "mean" => bytes * 1.0,
             "max" => bytes,
             "p50" => bytes,
             "p95" => bytes
           }

    assert report["flat_heap_bytes"]["max"] > 0
    assert length(report["largest"]) == 10
    refute Enum.any?(report["largest"], &Map.has_key?(&1, "key"))
    refute inspect(report) =~ "secret"
  end

  test "duplicate bags count repeated keys at the configured position" do
    t = :ets.new(:dupes, [:duplicate_bag, {:keypos, 2}])
    :ets.insert(t, [{"secret", "hot"}, {"secret", "hot"}, {"secret", {:hidden, 42}}])
    args = %{"table" => inspect(t)}
    report = query("ets_analysis", args)
    assert report["coverage"]["complete"]

    assert report["bag"] == %{
             "distinct_keys" => 2,
             "top_keys" => [%{"count" => 2}, %{"count" => 1}]
           }

    refute inspect(report) =~ ~r/hot|hidden|secret/
    visible = query("ets_analysis", Map.put(args, "include_keys", true))
    assert [%{"key" => "hot", "count" => 2}, %{"key" => "[OMITTED]"}] = visible["bag"]["top_keys"]
    refute inspect(visible) =~ ~r/hidden|secret/
  end

  test "opt-in keys distinguish atoms and binaries and omit long or invalid text" do
    t = :ets.new(:mixed, [:bag])

    for key <- [:hot, "hot", 1, <<255>>, String.duplicate("x", 81)],
        do: :ets.insert(t, {key, :value})

    report = query("ets_analysis", %{"table" => inspect(t), "include_keys" => true})
    keys = Enum.map(report["bag"]["top_keys"], &{&1["key_type"], &1["key"]})
    assert {"atom", "hot"} in keys
    assert {"binary", "hot"} in keys
    assert {"integer", 1} in keys
    assert Enum.count(keys, &(&1 == {nil, "[OMITTED]"})) == 2
  end

  test "a single hot bag key respects the record limit" do
    t = :ets.new(:bag, [:bag])
    for i <- 1..1500, do: :ets.insert(t, {:hot, i})
    report = query("ets_analysis", %{"table" => inspect(t), "limit" => 30})
    assert report["bag"]["top_keys"] == [%{"count" => 30}]
    assert report["coverage"]["stop"] == "limit"
  end

  test "an oversized record stops sampling before it enters the statistics" do
    t = :ets.new(:budget, [:ordered_set])
    :ets.insert(t, [{1, "small"}, {2, :binary.copy("a", 1_100_000)}])
    report = query("ets_analysis", %{"table" => inspect(t)})
    assert %{"sampled" => 1, "stop" => "byte_limit"} = report["coverage"]
    assert report["external_bytes"]["max"] == :erlang.external_size({1, "small"})
  end

  test "deleting and replacing a named table after resolution cannot redirect analysis" do
    t = :ets.new(:replace_test, [:named_table])
    {:ok, id, meta} = Ets.resolve("replace_test")
    :ets.delete(t)
    :ets.new(t, [:named_table])
    :ets.insert(t, {1, "replacement"})
    assert {:error, "ETS table disappeared" <> _} = EtsAnalysis.run(id, meta, 200, true)
    assert {:error, _} = Ets.resolve(meta.id)
  end

  test "concurrent scans fail fast" do
    t = :ets.new(:busy, [])

    :global.trans(
      {EtsAnalysis, self()},
      fn ->
        task = Task.async(fn -> Tools.call("ets_analysis", %{"table" => inspect(t)}, @data) end)
        assert {:error, "An ETS analysis is already running"} = Task.await(task)
      end,
      [node()]
    )
  end

  test "rejects invalid inputs without interning unknown names" do
    unknown = "unknown_ets_#{System.unique_integer([:positive])}"
    assert {:error, _} = Ets.resolve(unknown)
    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
    assert {:error, _} = Ets.resolve("#Reference<invalid>")
    t = :ets.new(:args, [])

    for args <- [
          %{"limit" => 0},
          %{"limit" => 1001},
          %{"limit" => 1.5},
          %{"include_keys" => "true"},
          %{"extra" => 1}
        ] do
      assert {:error, _} = Tools.call("ets_analysis", Map.put(args, "table", inspect(t)), @data)
    end

    assert {:error, _} =
             Tools.call("ets_table", %{"table" => inspect(t), "include_keys" => true}, @reader)
  end
end
