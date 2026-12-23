defmodule CortexEx.BroadwayTest do
  use ExUnit.Case
  alias CortexEx.{BroadwayTracker, Recorder}
  alias CortexEx.Diagnostics.{Cache, RabbitMQ}
  alias CortexEx.MCP.Tools

  @reader {:member, %{write: false, intrusive: false, read_data: false}}

  defmodule Pipeline do
    use Broadway

    def start_link(opts) do
      Broadway.start_link(__MODULE__,
        name: __MODULE__,
        context: %{token: "secret-context"},
        producer: [module: {Broadway.DummyProducer, []}, concurrency: 1],
        processors: [default: [concurrency: 2]],
        batchers: if(opts[:batch], do: [default: [batch_size: 1, concurrency: 1]], else: [])
      )
    end

    @impl true
    def handle_message(_, %{data: :fail} = msg, _),
      do: Broadway.Message.failed(msg, "secret-reason")

    def handle_message(_, msg, _), do: msg
    @impl true
    def handle_batch(_, messages, _, _) do
      Enum.map(messages, fn
        %{data: :batch_fail} = msg -> Broadway.Message.failed(msg, "secret-batch")
        msg -> msg
      end)
    end
  end

  setup do
    Cache.clear()

    on_exit(fn ->
      Application.delete_env(:cortex_ex, :broadway_queues)
      Application.delete_env(:cortex_ex, :rabbitmq)
      Cache.clear()
      Supervisor.terminate_child(CortexEx.Supervisor, Recorder)
      Supervisor.restart_child(CortexEx.Supervisor, Recorder)
    end)
  end

  defp tool(name, args \\ %{}) do
    assert {:ok, json} = Tools.call(name, args, @reader)
    refute json =~ "secret"
    Jason.decode!(json)
  end

  defp start(batch) do
    start_supervised!({Pipeline, batch: batch})
    :sys.get_state(BroadwayTracker)
    assert [%{"name" => name}] = tool("broadway")["pipelines"]
    assert name == inspect(Pipeline)
  end

  defp push(data) do
    ref = Broadway.test_message(Pipeline, data)
    assert_receive {:ack, ^ref, _, _}, 1000
  end

  defp metrics do
    [pipeline] = tool("broadway_metrics", %{"pipeline" => inspect(Pipeline)})["pipelines"]
    pipeline["metrics"]
  end

  defp wait(fun, left \\ 100)
  defp wait(_, 0), do: flunk("expected Broadway telemetry")

  defp wait(fun, left) do
    unless fun.() do
      Process.sleep(5)
      wait(fun, left - 1)
    end
  end

  test "inventory shows real stage concurrency, sampled memory and mailbox size" do
    start(true)
    [p] = tool("broadway")["pipelines"]
    assert p["partial"] == false

    assert Enum.map(p["topology"], & &1["stage"]) ==
             ~w(producer processor batcher batch_processor)

    assert Enum.at(p["topology"], 1)["concurrency"] == 2

    for stage <- p["topology"] do
      assert stage["observed"] == stage["concurrency"]
      assert is_integer(stage["memory_bytes"]) and stage["memory_bytes"] > 0
      assert is_integer(stage["max_mailbox"])
    end

    stop_supervised!(Pipeline)
    wait(fn -> tool("broadway")["pipelines"] == [] end)
  end

  test "counts terminal outcomes once across forwarding, processor and batch failures" do
    start(true)
    push("secret-payload")
    push(:fail)
    push(:batch_fail)
    wait(fn -> metrics()["failed"] == 2 end)
    assert %{"successful" => 1, "failed" => 2, "stages" => stages} = metrics()

    assert %{"forwarded" => 2, "successful" => 0, "failed" => 1, "latency_samples" => 3} =
             Enum.find(stages, &(&1["stage"] == "processor"))

    assert %{"successful" => 1, "failed" => 1, "latency_samples" => 2} =
             Enum.find(stages, &(&1["stage"] == "batch_processor"))

    assert Enum.any?(tool("broadway_diagnose")["findings"], &(&1["type"] == "broadway_failures"))

    assert Enum.any?(
             tool("diagnose", %{"quick" => true, "limit" => 50})["findings"],
             &(&1["type"] == "broadway_failures")
           )

    {_, [{_, table, _}]} = BroadwayTracker.pipelines()
    refute inspect(:ets.tab2list(table), limit: :infinity) =~ "secret"
  end

  test "bounds samples, calculates latency percentiles and resets after a restart" do
    start(false)
    push("secret-message")
    wait(fn -> metrics()["successful"] == 1 end)

    for i <- 1..130 do
      :telemetry.execute(
        [:broadway, :processor, :message, :stop],
        %{duration: System.convert_time_unit(i * 10, :millisecond, :native)},
        %{topology_name: Pipeline, processor_key: :default, message: "secret-data"}
      )
    end

    assert [
             %{
               "latency_samples" => 128,
               "p50_ms" => 660.0,
               "p95_ms" => 1240.0,
               "p99_ms" => 1290.0
             }
           ] = metrics()["stages"]

    assert Enum.any?(tool("broadway_diagnose")["findings"], &(&1["type"] == "broadway_latency"))
    stop_supervised!(Pipeline)
    start(false)
    assert metrics()["successful"] == 0
    assert metrics()["stages"] == []
  end

  test "correlates explicit queue mapping with broker and history without exposing config" do
    plug = fn conn, _ ->
      body =
        case conn.request_path do
          "/api/nodes" -> [%{mem_alarm: false, disk_free_alarm: false}]
          _ -> [%{name: "orders", vhost: "/", messages_ready: 12, consumers: 2}]
        end

      Plug.Conn.send_resp(conn, 200, Jason.encode!(body))
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    Application.put_env(:cortex_ex, :rabbitmq,
      url: "http://127.0.0.1:#{port}",
      username: "test",
      password: "secret-pass"
    )

    collector = start_supervised!(RabbitMQ)
    :sys.get_state(collector)
    Application.put_env(:cortex_ex, :broadway_queues, %{Pipeline => "orders"})
    start(false)
    push(:fail)
    wait(fn -> metrics()["failed"] == 1 end)
    assert [%{"rabbitmq" => %{"messages_ready" => 12}}] = tool("broadway_diagnose")["pipelines"]
    assert {:ok, _} = Tools.call("record", %{"action" => "capture"})
    assert "broadway_failures" in tool("snapshot")["sample"]["alerts"]

    assert [
             %{
               "pipeline" => %{"metrics" => %{"failed" => 1}},
               "queue" => %{"messages_ready" => 12}
             }
           ] = tool("history", %{"pipeline" => inspect(Pipeline)})["samples"]

    assert [%{"broadway" => [%{"queue" => "orders"}]}] =
             tool("history", %{"rabbitmq_queue" => "orders"})["samples"]
  end

  test "queue pressure needs backlog and an established window, mailbox pressure is independent" do
    row = %{
      name: "Orders",
      queue: "orders",
      rabbitmq: %{messages_ready: 10, publish_rate: 8},
      topology: [%{stage: :processor, max_mailbox: 100}],
      metrics: %{messages_per_second: 4.0, window_seconds: 5, failed: 0, stages: []}
    }

    types = fn p ->
      for {_, item} <- CortexEx.Diagnostics.Broadway.findings(%{pipelines: [p]}), do: item.type
    end

    assert types.(row) == [:broadway_mailbox]
    ready = put_in(row, [:metrics, :window_seconds], 25)
    assert types.(ready) == [:broadway_mailbox, :broadway_queue_pressure]
    assert types.(put_in(ready, [:rabbitmq, :messages_ready], 0)) == [:broadway_mailbox]
    assert types.(%{ready | rabbitmq: nil}) == [:broadway_mailbox]
  end

  test "expired counts and latency samples do not leak into the next window" do
    table = :ets.new(:test_window, [:set])
    old = System.monotonic_time(:second) - 61
    :ets.insert(table, {{:count, :processor, :default, old}, 10, 2, 0})
    :ets.insert(table, {{:time, :processor, :default, 0}, old, 1000})
    assert %{successful: 0, failed: 0, stages: []} = BroadwayTracker.metrics(table, old * 1000)
  end

  test "strict optional filters and no need for a broker" do
    for name <- ~w(broadway broadway_metrics broadway_diagnose) do
      assert %{"pipelines" => []} = tool(name, %{"pipeline" => "unknown"})

      for bad <- [%{"pipeline" => nil}, %{"pipeline" => " "}, %{"payload" => true}] do
        assert {:error, _} = Tools.call(name, bad, @reader)
      end
    end

    assert {:error, _} = Tools.call("history", %{"pipeline" => "a", "repo" => "b"})
    assert {:error, _} = Tools.call("history", %{"pipeline" => "a", "rabbitmq_queue" => "b"})
  end
end
