defmodule CortexEx.BanditTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  alias CortexEx.Diagnostics.{HTTPServer, PhoenixHealth}
  alias CortexEx.RuntimeInspection.BanditWatch

  @reader {:member, %{write: false, read_data: false, intrusive: false}}
  @active {:member, %{write: false, read_data: false, intrusive: true}}
  @watch %{"reason" => "INC-46", "duration_ms" => 700}

  defmodule Router do
    use Phoenix.Router
    get("/profiles/:id", CortexEx.BanditTest, :show)
    get("/profiles/latest", CortexEx.BanditTest, :latest)
    post("/profiles/latest", CortexEx.BanditTest, :update)
  end

  def init(opts), do: opts
  def call(conn, _), do: conn

  setup do
    CortexEx.RequestTracker.clear_requests()
    on_exit(fn -> CortexEx.RequestTracker.clear_requests() end)
  end

  defp server(acceptors \\ 1) do
    owner = self()

    plug = fn conn, _ ->
      send(owner, {:processing, self()})

      receive do
        :reply -> Plug.Conn.send_resp(conn, 200, "ok")
      after
        2000 -> Plug.Conn.send_resp(conn, 503, "busy")
      end
    end

    pid =
      start_supervised!(
        {Bandit,
         plug: plug,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [
           num_acceptors: acceptors,
           num_connections: 1,
           max_connections_retry_count: 1,
           max_connections_retry_wait: 200
         ]}
      )

    {:ok, addr} = ThousandIsland.listener_info(pid)
    addr
  end

  defp connect({ip, port}) do
    {:ok, s} = :gen_tcp.connect(ip, port, [:binary, active: false], 1000)
    s
  end

  defp wait_for(fun, n \\ 100)
  defp wait_for(_, 0), do: flunk("condition timed out")

  defp wait_for(fun, n) do
    if !fun.() do
      Process.sleep(5)
      wait_for(fun, n - 1)
    end
  end

  defp watching? do
    Enum.any?(
      :telemetry.list_handlers([:thousand_island, :acceptor, :spawn_error]),
      &match?(%{id: {BanditWatch, _}}, &1)
    )
  end

  test "passive report includes Phoenix without any listeners, validates input and omits raw requests" do
    conn =
      Plug.Test.conn(:get, "/secret?token=secret")
      |> Plug.Conn.put_private(:phoenix_controller, Router)
      |> Plug.Conn.put_private(:phoenix_action, :show)

    CortexEx.RequestTracker.track_request(conn, 701)
    # Wait for the asynchronous tracker to timestamp the request before the window closes.
    assert [%{duration_ms: 701}] = CortexEx.RequestTracker.get_recent_requests(1)

    assert {:ok, json} = Tools.call("bandit", %{"window_ms" => 1000}, @reader)
    refute json =~ "secret"
    result = Jason.decode!(json)
    assert result["server"]["status"] == "no_listener"
    assert Enum.any?(result["requests"]["slow_endpoints"], &(&1["endpoint"] =~ "Router.show"))
    router = Enum.find(result["phoenix"]["routers"], &(&1["router"] == inspect(Router)))

    assert [%{"path" => "/profiles/latest", "earlier" => "/profiles/:id"}] =
             router["possible_shadows"]

    refute watching?()

    for args <- [%{"window_ms" => 0}, %{"window_ms" => 300_001}, %{"duration_ms" => 500}] do
      assert {:error, _} = Tools.call("bandit", args)
    end

    assert {:error, _} = Tools.call("bandit_watch", %{}, @active)
    assert {:error, {:forbidden, :intrusive}} = Tools.call("bandit_watch", @watch, @reader)
  end

  test "route ordering accounts for wildcard verbs and glob segments" do
    paths = [
      %{verb: :*, path: "/api/*rest"},
      %{verb: :get, path: "/api/v1/token"},
      %{verb: :get, path: "/other"}
    ]

    assert [%{path: "/api/v1/token"}] = PhoenixHealth.shadows(paths)
  end

  test "diagnose warns on a full partition even when the listener still has capacity" do
    socket = connect(server(2))
    wait_for(fn -> match?([%{connections: 1}], HTTPServer.snapshot().listeners) end)
    report = CortexEx.Diagnostics.run(true, 50)
    assert [%{capacity: 2, full_partitions: 1, utilization_pct: 50.0}] = report.bandit.listeners
    assert Enum.any?(report.findings, &match?(%{type: :http_capacity, severity: :warning}, &1))
    :gen_tcp.close(socket)
  end

  test "distinguishes a waiting socket, occupied request and a blocked acceptor on a real listener" do
    addr = server()
    first = connect(addr)

    wait_for(fn ->
      match?([%{sampled_connections: %{idle: 1}}], HTTPServer.snapshot().listeners)
    end)

    :ok = :gen_tcp.send(first, "GET /secret HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert_receive {:processing, pid}, 1000
    second = connect(addr)

    wait_for(fn ->
      match?([%{acceptors: %{capacity_wait: 1}}], HTTPServer.snapshot().listeners)
    end)

    server = HTTPServer.snapshot()

    assert [%{capacity: 1, connections: 1, full_partitions: 1, sampled_connections: %{busy: 1}}] =
             server.listeners

    assert [{_, %{type: :http_capacity, severity: :critical}}] = HTTPServer.findings(server)
    assert {:error, :closed} = :gen_tcp.recv(second, 0, 1000)
    send(pid, :reply)
    :gen_tcp.close(first)
  end

  test "counts a real refusal and channel activity without recording payloads, then detaches" do
    addr = server()
    task = Task.async(fn -> Tools.call("bandit_watch", @watch, @active) end)
    wait_for(&watching?/0)
    first = connect(addr)
    wait_for(fn -> match?([%{connections: 1}], HTTPServer.snapshot().listeners) end)
    second = connect(addr)

    :telemetry.execute(
      [:phoenix, :channel_handled_in],
      %{duration: System.convert_time_unit(600, :millisecond, :native)},
      %{socket: %Phoenix.Socket{topic: "secret"}, event: "message", params: %{}}
    )

    :telemetry.execute([:thousand_island, :acceptor, :spawn_error], %{error: "secret"}, %{})
    CortexEx.RequestTracker.track_request(Plug.Test.conn(:get, "/secret"), 10)
    assert {:error, :closed} = :gen_tcp.recv(second, 0, 1000)
    :gen_tcp.close(first)
    assert {:ok, json} = Task.await(task)
    refute watching?()
    refute json =~ "secret"
    result = Jason.decode!(json)

    assert %{
             "opened" => 1,
             "possible_refusals" => 1,
             "spawn_errors" => 1,
             "slow_channel_events" => 1
           } = result["events"]

    assert result["requests"]["p95_ms"] == 10
  end
end
