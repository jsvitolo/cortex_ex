defmodule CortexEx.SocketsTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  @reader {:member, %{read_data: false, write: false, intrusive: false}}
  @active {:member, %{read_data: false, write: false, intrusive: true}}
  @loopback {127, 0, 0, 1}
  @watch %{"duration_ms" => 350, "reason" => "INC-49"}

  defp read(name, args) do
    assert {:ok, json} = Tools.call(name, args, @reader)
    refute json =~ "127.0.0.1"
    refute json =~ "secret"
    Jason.decode!(json)
  end

  defp pair(backend) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        {:inet_backend, backend},
        :binary,
        ip: @loopback,
        active: false,
        sndbuf: 4096,
        send_timeout: 500
      ])

    {:ok, port} = :inet.port(listener)

    {:ok, client} =
      :gen_tcp.connect(
        @loopback,
        port,
        [{:inet_backend, backend}, :binary, active: false, recbuf: 4096],
        1000
      )

    {:ok, server} = :gen_tcp.accept(listener, 1000)
    :gen_tcp.close(listener)
    {client, server}
  end

  test "groups UDP by actual controlling process without counting wrappers twice" do
    for b <- [:inet, :socket] do
      {:ok, _} = :gen_udp.open(0, [{:inet_backend, b}, active: false, ip: @loopback])
    end

    {:ok, raw} = :socket.open(:inet, :dgram, :udp)
    :ok = :socket.bind(raw, %{family: :inet, addr: @loopback, port: 0})
    report = read("socket_tuning", %{"window_ms" => 50})
    owner = inspect(self())
    assert Enum.find(report["owners"], &(&1["owner"] == owner))["counts"]["udp"] == 3
    rows = Enum.filter(report["entries"], &(&1["owner"] == owner and &1["kind"] == "udp"))
    assert Enum.sort(Enum.map(rows, & &1["backend"])) == ~w(inet native socket)
    assert Enum.all?(rows, &(&1["signals"] == []))

    for row <- rows do
      assert [item] = read("port_info", %{"port" => row["port"]})["entries"]
      assert item["owner"] == owner
      assert item["kind"] == "udp"
    end

    :ok = :socket.close(raw)
  end

  test "compares traffic on both TCP backends and retains active and Nagle options" do
    for backend <- [:inet, :socket] do
      {client, server} = pair(backend)
      :ok = :inet.setopts(server, nodelay: true)
      task = Task.async(fn -> read("socket_tuning", %{"window_ms" => 250}) end)
      Process.sleep(85)
      :ok = :gen_tcp.send(server, "secret")
      assert {:ok, "secret"} = :gen_tcp.recv(client, 6, 1000)
      rows = Task.await(task)["entries"]

      row =
        Enum.find(
          rows,
          &(&1["owner"] == inspect(self()) and &1["kind"] == "tcp" and
              &1["delta"]["output_bytes"] == 6)
        )

      assert row["options"]["nodelay"]
      assert row["options"]["active"] == false
      assert row["elapsed_ms"] >= 250
      assert row["signals"] == []
      :gen_tcp.close(server)
      :gen_tcp.close(client)
    end
  end

  test "reports small writes only with measured traffic and Nagle enabled" do
    {client, server} = pair(:inet)
    :ok = :inet.setopts(server, nodelay: false)
    args = %{"port" => inspect(server), "window_ms" => 300}
    task = Task.async(fn -> read("socket_tuning", args) end)
    Process.sleep(90)
    for _ <- 1..20, do: :ok = :gen_tcp.send(server, "x")
    {:ok, _} = :gen_tcp.recv(client, 20, 1000)
    assert [row] = Task.await(task)["entries"]
    assert row["mean_send_bytes"] == 1.0
    assert "small_writes_with_nagle" in row["signals"]
    :gen_tcp.close(server)
    :gen_tcp.close(client)
  end

  test "an idle TCP socket has no warning and a non-reading peer leaves a measured queue" do
    {client, server} = pair(:inet)
    args = %{"port" => inspect(server), "window_ms" => 75}
    assert [%{"signals" => [], "queue_bytes" => 0}] = read("socket_tuning", args)["entries"]
    sender = Task.async(fn -> :gen_tcp.send(server, :binary.copy("x", 4_000_000)) end)
    Process.sleep(50)
    assert [row] = read("socket_tuning", args)["entries"]
    assert row["queue_bytes"] > 0
    assert "queued_at_both_samples" in row["signals"]
    :gen_tcp.close(client)
    Task.await(sender)
    :gen_tcp.close(server)
  end

  test "a closed port leaves a partial result, and invalid inputs fail closed" do
    {:ok, port} = :gen_udp.open(0, ip: @loopback)
    args = %{"port" => inspect(port), "window_ms" => 250}
    task = Task.async(fn -> read("socket_tuning", args) end)
    Process.sleep(90)
    :gen_udp.close(port)
    result = Task.await(task)
    assert result["coverage"]["partial"]
    assert [%{"status" => "closed_or_unavailable"}] = result["entries"]
    assert {:error, _} = Tools.call("port_info", %{"port" => inspect(port)})

    for args <- [
          %{"window_ms" => 49},
          %{"window_ms" => 3001},
          %{"port" => nil},
          %{"address" => "secret"}
        ] do
      assert {:error, _} = Tools.call("socket_tuning", args)
    end

    assert {:error, _} = Tools.call("trace_port", %{"reason" => ""})
    assert {:error, _} = Tools.call("trace_port", Map.put(@watch, "port", "#Socket<1.2>"))
    assert {:error, {:forbidden, :intrusive}} = Tools.call("trace_port", @watch, @reader)
  end

  if Code.ensure_loaded?(:trace) and function_exported?(:trace, :port, 4) do
    defp wait_trace(0), do: flunk("port trace did not start")

    defp wait_trace(attempts) do
      unless Keyword.has_key?(:trace.session_info(:all), :cortex_ex_ports) do
        Process.sleep(5)
        wait_trace(attempts - 1)
      end
    end

    test "caps lifecycle events and destroys only its own session" do
      task =
        Task.async(fn -> Tools.call("trace_port", %{@watch | "duration_ms" => 1500}, @active) end)

      wait_trace(100)

      for _ <- 1..120 do
        {:ok, s} = :gen_udp.open(0, ip: @loopback)
        :gen_udp.close(s)
      end

      assert {:ok, json} = Task.await(task)
      assert %{"stop" => "event_limit", "events" => 200} = Jason.decode!(json)
      refute Keyword.has_key?(:trace.session_info(:all), :cortex_ex_ports)
    end

    test "an exact port trace ignores other opens and counts its own close" do
      {:ok, s} = :gen_udp.open(0, ip: @loopback)

      task =
        Task.async(fn ->
          Tools.call("trace_port", Map.put(@watch, "port", inspect(s)), @active)
        end)

      wait_trace(100)
      {:ok, other} = :gen_udp.open(0, ip: @loopback)
      :gen_udp.close(other)
      :gen_udp.close(s)
      assert {:ok, json} = Task.await(task)
      assert %{"opened" => 0, "closed" => 1} = Jason.decode!(json)
    end

    test "counts lifecycle events and volume without collecting payloads or disturbing another session" do
      exe = System.find_executable("cat")
      port = Port.open({:spawn_executable, exe}, [:binary])
      session = :trace.session_create(:existing_ports, self(), [])

      try do
        :trace.port(session, port, true, [:ports])
        assert [row] = read("port_info", %{"port" => inspect(port)})["entries"]
        assert row["kind"] == "external"
        refute inspect(row) =~ exe
        task = Task.async(fn -> Tools.call("trace_port", @watch, @active) end)
        Process.sleep(90)
        other = Port.open({:spawn_executable, exe}, [:binary])
        Port.close(other)
        Port.command(port, "secret")
        assert_receive {^port, {:data, "secret"}}, 1000
        assert {:ok, json} = Task.await(task)
        refute json =~ "secret"
        refute json =~ exe
        report = Jason.decode!(json)
        assert report["opened"] >= 1 and report["closed"] >= 1
        assert report["input_bytes"] >= 6 and report["output_bytes"] >= 6
        assert {:flags, flags} = :trace.info(session, port, :flags)
        assert :ports in flags
      after
        :trace.session_destroy(session)
        Port.close(port)
      end
    end
  end
end
