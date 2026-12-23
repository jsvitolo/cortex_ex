defmodule CortexEx.RabbitMQTest do
  use ExUnit.Case
  alias CortexEx.Diagnostics.{Cache, RabbitMQ}
  alias CortexEx.Diagnostics.RabbitMQ.Client
  alias CortexEx.MCP.Tools
  alias CortexEx.Recorder

  @reader {:member, %{write: false, intrusive: false, read_data: false}}

  setup do
    Cache.clear()

    on_exit(fn ->
      Application.delete_env(:cortex_ex, :rabbitmq)
      Cache.clear()
      Supervisor.terminate_child(CortexEx.Supervisor, Recorder)
      Supervisor.restart_child(CortexEx.Supervisor, Recorder)
    end)
  end

  defp server(responder) do
    owner = self()

    plug = fn conn, _ ->
      send(
        owner,
        {conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
         URI.decode_query(conn.query_string)}
      )

      {code, body} = responder.(conn.request_path)
      Plug.Conn.send_resp(conn, code, Jason.encode!(body))
    end

    pid = start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    [
      url: "http://127.0.0.1:#{port}",
      username: "test",
      password: "private-pass",
      dead_letter_queues: ["failed"]
    ]
  end

  defp tool(name, args \\ %{}) do
    assert {:ok, json} = Tools.call(name, args, @reader)
    refute json =~ "private"
    Jason.decode!(json)
  end

  defp row(name, ready, consumers) do
    %{
      name: name,
      vhost: "/",
      consumers: consumers,
      messages_ready: ready,
      messages: ready + 120,
      messages_unacknowledged: 120,
      memory: 1024,
      state: "running",
      arguments: %{unexpected: "private-argument"},
      message_stats: %{
        publish_details: %{rate: 30.0},
        deliver_get_details: %{rate: 10.0},
        ack_details: %{rate: 0},
        redeliver_details: %{rate: 3.0},
        secret: "private-value"
      }
    }
  end

  test "disabled by default, no arbitrary URLs or queue management operations" do
    for name <- ~w(rabbitmq_queues rabbitmq_diagnose) do
      assert %{"status" => "disabled"} = tool(name)

      for args <- [
            %{"url" => "http://other"},
            %{"queue" => nil},
            %{"queue" => ""},
            %{"action" => "delete"}
          ] do
        assert {:error, _} = Tools.call(name, args)
      end
    end

    for args <- [%{"rabbitmq_queue" => nil}, %{"rabbitmq_queue" => "a", "repo" => "b"}] do
      assert {:error, _} = Tools.call("history", args)
    end

    for url <- ["http://broker.example.com", "https://user:password@broker", "https://broker/api"] do
      assert %{reason: :invalid_config} = Client.collect(url: url, username: "a", password: "b")
    end
  end

  test "reads one vhost, sanitizes metrics and surfaces alarms, pressure and recorded history" do
    {:ok, state} = Agent.start_link(fn -> 8 end)

    config =
      server(fn
        "/api/nodes" ->
          {200, [%{mem_alarm: true, disk_free_alarm: false}]}

        _ ->
          {200,
           %{
             total_count: 3,
             items: [
               row("orders", Agent.get(state, & &1), 2),
               row("failed", 5, 0),
               row("stalled", 10, 0)
             ]
           }}
      end)

    Application.put_env(:cortex_ex, :rabbitmq, config)
    collector = start_supervised!(RabbitMQ)
    :sys.get_state(collector)
    auth = "Basic " <> Base.encode64("test:private-pass")
    assert_receive {"GET", "/api/queues/%2F", [^auth], %{"page_size" => "100"}}
    assert_receive {"GET", "/api/nodes", [^auth], _}

    assert %{"queues" => [%{"messages_ready" => 8, "memory" => 1024, "publish_rate" => 30.0}]} =
             tool("rabbitmq_queues", %{"queue" => "orders"})

    result = tool("rabbitmq_diagnose")
    types = Enum.map(result["findings"], & &1["type"])

    for type <-
          ~w(resource_alarm no_consumers dead_letters unacknowledged backlog redeliveries slow_consumers) do
      assert ("rabbitmq_" <> type) in types
    end

    no_consumers =
      for %{"type" => "rabbitmq_no_consumers", "evidence" => q} <- result["findings"],
          do: q["name"]

    assert no_consumers == ["stalled"]
    assert %{"checked" => 0} = tool("rabbitmq_diagnose", %{"queue" => "missing"})
    report = tool("diagnose", %{"quick" => true, "limit" => 50})
    assert report["rabbitmq"]["total"] == 3
    assert Enum.any?(report["findings"], &(&1["type"] == "rabbitmq_resource_alarm"))
    assert {:ok, _} = Tools.call("record", %{"action" => "capture"})
    assert "rabbitmq_no_consumers" in tool("snapshot")["sample"]["alerts"]
    Agent.update(state, fn _ -> 17 end)
    send(collector, :poll)
    :sys.get_state(collector)
    Tools.call("record", %{"action" => "start"})
    timer = :sys.get_state(Recorder).timer
    :erlang.cancel_timer(timer)
    send(Recorder, {:timeout, timer, :sample})
    history = tool("history", %{"rabbitmq_queue" => "orders"})
    assert Enum.map(history["samples"], & &1["queue"]["messages_ready"]) == [8, 17]

    assert [%{"name" => "orders", "delta" => %{"messages_ready" => 9}}] =
             history["trend"]["rabbitmq_deltas"]

    assert Enum.all?(history["samples"], &Map.has_key?(&1, "http_p95_ms"))
    assert Enum.all?(tool("history")["samples"], &is_nil(&1["rabbitmq"]["queues"]))

    assert Enum.all?(
             tool("history", %{"rabbitmq_queue" => "missing"})["samples"],
             &is_nil(&1["queue"])
           )

    Agent.stop(state)
  end

  test "partial coverage and missing rates are explicit, other vhosts stay out" do
    config =
      server(fn
        "/api/nodes" ->
          {403, "private"}

        _ ->
          {200,
           %{
             total_count: 101,
             items: [
               %{vhost: "/", name: "idle", messages_ready: 0, consumers: 0},
               %{vhost: "other", name: "private"}
             ]
           }}
      end)

    data = Client.collect(config)

    assert %{status: :partial, truncated: true, alarms: nil, queues: [%{publish_rate: nil}]} =
             data

    assert RabbitMQ.findings(data) == []
    refute inspect(data) =~ "private"
  end

  test "never follows redirects with the monitoring credentials" do
    owner = self()

    plug = fn conn, _ ->
      send(owner, {:path, conn.request_path})
      conn |> Plug.Conn.put_resp_header("location", "/private") |> Plug.Conn.send_resp(302, "")
    end

    pid = start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    assert %{status: :unavailable, reason: :http_error} =
             Client.collect(
               url: "http://127.0.0.1:#{port}",
               username: "monitor",
               password: "private",
               vhost: "team/a"
             )

    assert_receive {:path, "/api/queues/team%2Fa"}
    refute_receive {:path, _}
  end

  test "authentication failures do not expose secrets or break diagnose" do
    config = server(fn _ -> {401, "private-error"} end)
    Application.put_env(:cortex_ex, :rabbitmq, config)
    collector = start_supervised!(RabbitMQ)
    :sys.get_state(collector)
    assert %{"status" => "unavailable", "reason" => "access_denied"} = tool("rabbitmq_diagnose")
    assert tool("diagnose", %{"quick" => true})["rabbitmq"]["status"] == "unavailable"
  end
end
