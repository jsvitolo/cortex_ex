defmodule CortexEx.RanchTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools

  @reader {:member, %{write: false, read_data: false, intrusive: false}}

  def init(req, owner) do
    send(owner, {:request, self()})

    receive do
      :reply -> {:ok, :cowboy_req.reply(200, %{}, "ok", req), owner}
    after
      5000 -> {:ok, :cowboy_req.reply(503, %{}, "timeout", req), owner}
    end
  end

  defp listener(max, handlers, count \\ 1) do
    ref = {"secret-listener", make_ref()}
    dispatch = :cowboy_router.compile([{:_, [{"/secret", __MODULE__, self()}]}])

    {:ok, _} =
      :cowboy.start_clear(
        ref,
        %{
          socket_opts: [ip: {127, 0, 0, 1}, port: 0],
          num_acceptors: count,
          num_conns_sups: count,
          max_connections: max
        },
        %{env: %{dispatch: dispatch}, stream_handlers: handlers}
      )

    on_exit(fn -> :cowboy.stop_listener(ref) end)
    {ref, :ranch.get_port(ref)}
  end

  defp report(name, args \\ %{}) do
    assert {:ok, json} = Tools.call(name, args, @reader)
    refute json =~ "secret"
    refute json =~ "PID"
    refute json =~ "127.0.0.1"
    Jason.decode!(json)
  end

  defp row(name, port) do
    Enum.find(report(name)["listeners"], &(&1["port"] == port))
  end

  defp wait_for(fun, n \\ 100)
  defp wait_for(_, 0), do: flunk("condition timed out")

  defp wait_for(fun, n) do
    unless fun.() do
      Process.sleep(10)
      wait_for(fun, n - 1)
    end
  end

  test "separates saturated and healthy listeners, tracks streams and keep-alive" do
    {_, port} = listener(1, [CortexEx.CowboyStream, :cowboy_stream_h])
    {_, healthy} = listener(3, [:cowboy_stream_h], 2)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1000)

    :ok =
      :gen_tcp.send(
        socket,
        "GET /secret HTTP/1.1\r\nHost: localhost\r\nAuthorization: secret\r\n\r\n"
      )

    assert_receive {:request, pid}, 1000

    assert %{
             "saturated" => true,
             "full_supervisors" => 1,
             "acceptors" => 1,
             "active_connections" => 1,
             "streams" => %{
               "in_flight" => 1,
               "busy_connections" => 1,
               "estimated_idle_connections" => 0
             }
           } = row("cowboy", port)

    assert %{
             "saturated" => false,
             "capacity" => 6,
             "supervisors" => 2,
             "max_connections_per_supervisor" => 3,
             "streams" => %{"status" => "unavailable"}
           } = row("ranch", healthy)

    assert %{"findings" => [%{"type" => "http_capacity"} | _]} =
             report("run_check", %{"check" => "cowboy"})

    send(pid, :reply)
    assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(socket, 0, 1000)
    wait_for(fn -> row("cowboy", port)["streams"]["estimated_idle_connections"] == 1 end)
    assert row("cowboy", port)["streams"]["in_flight"] == 0
    :gen_tcp.close(socket)
    wait_for(fn -> row("ranch", port)["all_connections"] == 0 end)
  end

  test "two streams on one connection count once and disconnect cleans up" do
    ref = make_ref()
    owner = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        opts = %{stream_handlers: []}
        {[], first} = CortexEx.CowboyStream.init(1, %{ref: ref}, opts)
        {[], _second} = CortexEx.CowboyStream.init(3, %{ref: ref}, opts)
        send(owner, :ready)

        receive do
          :finish_first -> CortexEx.CowboyStream.terminate(1, :normal, first)
        end

        send(owner, :finished)

        receive do
          :disconnect -> :ok
        end
      end)

    assert_receive :ready, 1000
    assert CortexEx.CowboyStream.counts(ref) == {2, 1}
    send(pid, :finish_first)
    assert_receive :finished, 1000
    assert CortexEx.CowboyStream.counts(ref) == {1, 1}
    send(pid, :disconnect)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 1000
    wait_for(fn -> CortexEx.CowboyStream.counts(ref) == {0, 0} end)
  end

  test "Ranch includes non-HTTP listeners and Cowboy filters them out" do
    ref = make_ref()

    {:ok, _} =
      :ranch.start_listener(
        ref,
        :ranch_tcp,
        %{socket_opts: [ip: {127, 0, 0, 1}, port: 0]},
        __MODULE__,
        %{}
      )

    on_exit(fn -> :ranch.stop_listener(ref) end)
    port = :ranch.get_port(ref)

    assert %{"adapter" => "ranch", "streams" => %{"status" => "not_applicable"}} =
             row("ranch", port)

    refute row("cowboy", port)
  end

  test "unlimited and suspended listeners, input validation" do
    {ref, port} = listener(:infinity, [:cowboy_stream_h])
    assert %{"capacity" => "infinity", "saturated" => false} = row("ranch", port)
    :ok = :ranch.suspend_listener(ref)

    assert Enum.any?(
             report("cowboy")["listeners"],
             &(&1["status"] == "suspended" and &1["acceptors"] == 0)
           )

    for name <- ~w(cowboy ranch) do
      assert {:error, _} = Tools.call(name, %{"ref" => "secret"}, @reader)
    end
  end
end
