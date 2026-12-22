defmodule CortexEx.ClusterTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  alias CortexEx.Diagnostics.Cluster
  @reader {:member, %{write: false, read_data: false, intrusive: false}}

  test "local snapshot works without a distributed node and quick diagnose excludes payloads" do
    assert {:ok, json} = Tools.call("cluster", %{"action" => "snapshot"}, @reader)
    assert %{"nodes" => [row], "partial" => false} = Jason.decode!(json)
    assert row["node"] == Atom.to_string(node())
    assert row["metrics"]["memory_bytes"] > 0
    assert is_list(row["history"]["samples"])
    assert {:ok, json} = Tools.call("cluster", %{"action" => "diagnose"}, @reader)

    assert %{"nodes" => [%{"diagnose" => %{"findings" => findings, "cache" => _}}]} =
             Jason.decode!(json)

    assert Enum.all?(findings, &(Map.keys(&1) -- ~w(type severity) == []))
    assert {:error, {:forbidden, :read}} = Tools.call("cluster", %{}, :denied)
  end

  test "only configured names can be selected and anonymous calls stay local" do
    old = Application.fetch_env(:cortex_ex, :cluster_nodes)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:cortex_ex, :cluster_nodes)
        {:ok, value} -> Application.put_env(:cortex_ex, :cluster_nodes, value)
      end
    end)

    other = "offline@127.0.0.1"
    Application.put_env(:cortex_ex, :cluster_nodes, [other])
    name = "unused-#{System.unique_integer([:positive])}@host"

    for args <- [
          %{"nodes" => [name]},
          %{"nodes" => [other, other]},
          %{"nodes" => []},
          %{"nodes" => [42]},
          %{"action" => "eval"},
          %{"timeout_ms" => 99},
          %{"timeout_ms" => 3001},
          %{"email" => "admin@example.org"}
        ] do
      assert {:error, _} = Tools.call("cluster", args, @reader)
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    assert {:ok, json} = Tools.call("cluster", %{}, @reader)

    assert %{"partial" => true, "nodes" => [%{"status" => "ok"}, %{"status" => "denied"}]} =
             Jason.decode!(json)
  end

  test "compares only responding nodes and distinguishes asymmetric observations from missing data" do
    a = %{
      node: "a",
      status: :ok,
      links: %{"b" => %{connected: true}, "c" => %{connected: true}},
      metrics: %{
        memory_bytes: 10,
        processes: 2,
        max_mailbox: 0,
        run_queue: 0,
        queue_per_scheduler: 0
      },
      versions: %{otp: "27", elixir: "1.18", cortex_ex: "0.6"},
      sampled_at_ms: 100
    }

    b = %{
      a
      | node: "b",
        links: %{"a" => %{connected: false}},
        metrics: %{a.metrics | max_mailbox: 120},
        versions: %{a.versions | otp: "28"},
        sampled_at_ms: 145
    }

    report = Cluster.summarize([a, b, %{node: "c", status: :timeout}], "compare")
    assert report.partial
    assert report.version_differences == [:otp]
    assert report.sample_spread_ms == 45
    assert report.comparison.max_mailbox.highest_nodes == ["b"]
    assert report.asymmetric_links == [%{connected_from: "a", missing_from: "b"}]
    assert Cluster.summarize([a, %{b | links: %{}}], "compare").asymmetric_links == []
  end
end
