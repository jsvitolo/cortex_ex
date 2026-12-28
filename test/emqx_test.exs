defmodule CortexEx.EMQXTest do
  use ExUnit.Case
  alias CortexEx.Diagnostics.EMQX
  alias CortexEx.Diagnostics.EMQX.Client
  alias CortexEx.MCP.Tools
  @reader {:member, %{write: false, read_data: false, intrusive: false}}

  setup do
    old = Application.fetch_env(:cortex_ex, :emqx)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:cortex_ex, :emqx)
        {:ok, config} -> Application.put_env(:cortex_ex, :emqx, config)
      end
    end)
  end

  defp tool(name \\ "emqx", args \\ %{}) do
    assert {:ok, json} = Tools.call(name, args, @reader)
    refute json =~ "private"
    Jason.decode!(json)
  end

  defp start(config) do
    Application.put_env(:cortex_ex, :emqx, config)
    pid = start_supervised!(EMQX)
    :sys.get_state(pid, 6000)
    pid
  end

  defp poll(pid) do
    send(pid, :poll)
    :sys.get_state(pid, 6000)
    tool()
  end

  defp server(response) do
    owner = self()

    plug = fn conn, _ ->
      send(
        owner,
        {conn.method, conn.request_path, Plug.Conn.get_req_header(conn, "authorization")}
      )

      {status, body} = response.(conn.request_path)
      Plug.Conn.send_resp(conn, status, Jason.encode!(body))
    end

    pid = start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    [url: "http://127.0.0.1:#{port}", api_key: "private-key", api_secret: "private-secret"]
  end

  test "disabled by default and rejects arbitrary endpoints and operations" do
    assert %{"status" => "disabled"} = tool()
    assert {:error, _} = Tools.call("emqx", %{"url" => "http://localhost"}, @reader)

    for config <- [
          [url: "http://broker"],
          [url: "https://a:b@broker"],
          [url: "https://broker/private"],
          [url: "https://broker", api_key: "a"]
        ] do
      assert {:error, :invalid_config} = Client.collect(config)
    end
  end

  test "filters metrics, reports changes, suppresses old counts, resets and outages" do
    state = start_supervised!({Agent, fn -> {3, "private-node"} end})

    config =
      server(fn path ->
        {n, node} = Agent.get(state, & &1)

        case path do
          "/status" ->
            {200,
             %{
               app_status: "running",
               broker_status: "started",
               node_name: node,
               rel_vsn: "v5.8.8"
             }}

          "/api/v5/prometheus/stats" when n == :down ->
            {403, %{reason: "private-error"}}

          "/api/v5/prometheus/stats" ->
            {200,
             %{
               client: "private",
               stats: %{emqx_sessions_count: 8},
               delivery: %{emqx_delivery_dropped_queue_full: n, emqx_delivery_dropped: n},
               olp: %{emqx_overload_protection_delay_timeout: n},
               session: %{emqx_session_takenover: n, emqx_session_discarded: "private"}
             }}
        end
      end)

    pid = start(config)
    assert_received {"GET", "/status", []}
    auth = "Basic " <> Base.encode64("private-key:private-secret")
    assert_received {"GET", "/api/v5/prometheus/stats", [^auth]}
    assert %{"findings" => [], "status" => "partial", "baseline" => "warming_up"} = tool()
    Agent.update(state, fn _ -> {5, "private-node"} end)
    assert %{"changes" => %{"queue_full" => 2}, "findings" => findings} = poll(pid)

    assert Enum.sort(Enum.map(findings, & &1["type"])) ==
             ~w(emqx_overload emqx_queue_full emqx_session_takeover)

    assert %{"status" => "critical"} = tool("run_check", %{"check" => "emqx"})
    assert %{"findings" => []} = poll(pid)
    Agent.update(state, fn _ -> {0, "private-node"} end)
    assert %{"baseline" => "reset", "findings" => []} = poll(pid)
    Agent.update(state, fn _ -> {10, "private-other"} end)
    assert %{"baseline" => "warming_up", "findings" => []} = poll(pid)
    Agent.update(state, fn _ -> {:down, "private-other"} end)
    assert %{"status" => "unavailable", "reason" => "access_denied", "findings" => []} = poll(pid)
  end

  if System.get_env("EMQX_TEST_URL") do
    test "real EMQX takes over a persistent session without revealing its ID" do
      pid = start(url: System.fetch_env!("EMQX_TEST_URL"))
      assert %{"status" => "ok", "version" => "5.8.8"} = tool()
      id = client_id()
      first = connect(id)
      second = connect(id)
      assert {:error, :closed} = :gen_tcp.recv(first, 0, 2000)

      assert %{
               "changes" => %{"session_takeovers" => 1},
               "findings" => [%{"type" => "emqx_session_takeover"}]
             } = poll(pid)

      :gen_tcp.close(second)
    end

    if System.get_env("EMQX_TEST_SMALL_QUEUE") == "1" do
      test "real EMQX signals delivery drops on a full offline queue" do
        pid = start(url: System.fetch_env!("EMQX_TEST_URL"))
        topic = client_id()
        sub = connect(client_id())
        payload = <<1::16, byte_size(topic)::16, topic::binary, 1>>
        :ok = :gen_tcp.send(sub, <<130, byte_size(payload), payload::binary>>)
        assert {:ok, <<144, 3, 1::16, 1>>} = :gen_tcp.recv(sub, 5, 2000)
        :ok = :gen_tcp.send(sub, <<224, 0>>)
        assert {:error, :closed} = :gen_tcp.recv(sub, 0, 2000)
        pub = connect(client_id())

        for packet <- 1..4 do
          body = <<byte_size(topic)::16, topic::binary, packet::16, "private">>
          :ok = :gen_tcp.send(pub, <<50, byte_size(body), body::binary>>)
          assert {:ok, <<64, 2, ^packet::16>>} = :gen_tcp.recv(pub, 4, 2000)
        end

        :gen_tcp.close(pub)

        assert %{
                 "changes" => %{"queue_full" => 2},
                 "findings" => [%{"type" => "emqx_queue_full"}]
               } = await_drops(pid, 30)
      end

      defp await_drops(pid, attempts) do
        current = Client.collect(url: System.fetch_env!("EMQX_TEST_URL"))
        {:ok, _, data} = current

        if data.counters.queue_full >= EMQX.snapshot().counters.queue_full + 2 or attempts == 0 do
          poll(pid)
        else
          Process.sleep(20)
          await_drops(pid, attempts - 1)
        end
      end
    end

    defp client_id, do: "private-" <> Base.encode16(:crypto.strong_rand_bytes(6))

    defp connect(id) do
      port = String.to_integer(System.fetch_env!("EMQX_TEST_PORT"))
      {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2000)
      body = <<4::16, "MQTT", 4, 0, 60::16, byte_size(id)::16, id::binary>>
      :ok = :gen_tcp.send(s, <<16, byte_size(body), body::binary>>)
      assert {:ok, <<32, 2, _, 0>>} = :gen_tcp.recv(s, 4, 2000)
      s
    end
  end
end
