if System.get_env("CORTEX_TEST_CLUSTER") == "1" do
  defmodule CortexEx.ClusterIntegrationTest do
    use ExUnit.Case
    alias CortexEx.{Cluster, Identity}
    alias CortexEx.MCP.Server
    @email "observer@example.org"

    defp start_peer(cookie) do
      {:ok, pid, name} =
        :peer.start(%{
          name: :peer.random_name(),
          host: ~c"127.0.0.1",
          longnames: true,
          connection: :standard_io,
          args: [
            ~c"+S",
            ~c"2",
            ~c"-setcookie",
            cookie,
            ~c"-kernel",
            ~c"inet_dist_use_interface",
            ~c"{127,0,0,1}"
          ]
        })

      on_exit(fn -> :peer.stop(pid) end)
      :ok = :peer.call(pid, :code, :add_paths, [:code.get_path()])
      {:ok, _} = :peer.call(pid, :application, :ensure_all_started, [:cortex_ex])
      :peer.call(pid, Application, :put_env, [:cortex_ex, :admins, [@email]])
      {pid, name}
    end

    defp query(pid, args) do
      request = %{
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "cluster", "arguments" => args}
      }

      identity = %Identity{
        email: @email,
        sub: "test",
        domain: "example.org",
        claims: %{"private" => "secret"}
      }

      result = :peer.call(pid, Server, :handle_request, [request, identity])
      [item] = result["result"]["content"]
      refute item["text"] =~ "secret"
      Jason.decode!(item["text"])
    end

    test "three nodes enforce destination permissions, expose backlog and return partial results on timeout" do
      cookie = :crypto.strong_rand_bytes(24) |> Base.url_encode64() |> to_charlist()
      {a, na} = start_peer(cookie)
      {b, nb} = start_peer(cookie)
      {c, nc} = start_peer(cookie)
      names = Enum.map([na, nb, nc], &Atom.to_string/1)

      for p <- [a, b, c],
          do: :peer.call(p, Application, :put_env, [:cortex_ex, :cluster_nodes, names])

      for {p, n} <- [{a, nb}, {a, nc}, {b, nc}], do: assert(:peer.call(p, Node, :connect, [n]))
      offline = "offline@127.0.0.1"
      :peer.call(a, Application, :put_env, [:cortex_ex, :cluster_nodes, names ++ [offline]])
      assert %{"nodes" => [%{"status" => "not_connected"}]} = query(a, %{"nodes" => [offline]})
      :peer.call(a, Application, :put_env, [:cortex_ex, :cluster_nodes, names])
      :peer.call(c, Application, :put_env, [:cortex_ex, :admins, []])
      assert %{"nodes" => [%{"status" => "denied"}]} = query(a, %{"nodes" => [to_string(nc)]})
      :peer.call(c, Application, :put_env, [:cortex_ex, :admins, [@email]])
      :peer.call(c, Application, :put_env, [:cortex_ex, :cluster_nodes, []])
      assert %{"nodes" => [%{"status" => "denied"}]} = query(a, %{"nodes" => [to_string(nc)]})
      :peer.call(c, Application, :put_env, [:cortex_ex, :cluster_nodes, names])
      :peer.call(b, GenServer, :call, [CortexEx.Recorder, :start])

      :peer.call(b, Code, :eval_string, [
        "p=spawn(fn -> Process.sleep(:infinity) end); for _ <- 1..500, do: send(p,:secret); :ok"
      ])

      result = query(a, %{"action" => "diagnose"})
      refute result["partial"]
      assert [%{}, busy, %{}] = result["nodes"]
      assert busy["metrics"]["max_mailbox"] >= 500
      assert busy["diagnose"]["findings"] != []
      assert busy["history"]["running"]
      assert [%{"metrics" => %{"memory_bytes" => _}} | _] = busy["history"]["samples"]
      assert is_integer(busy["links"][to_string(na)]["in_count"])
      :ok = :peer.call(c, :sys, :suspend, [Cluster])
      start = System.monotonic_time(:millisecond)
      partial = query(a, %{"timeout_ms" => 400})
      assert System.monotonic_time(:millisecond) - start < 1200
      assert partial["partial"]
      assert partial["asymmetric_links"] == []
      assert List.last(partial["nodes"])["status"] == "timeout"
      assert partial["comparison"]["max_mailbox"]["highest_nodes"] == [to_string(nb)]
    end
  end
end
