defmodule CortexEx.PrometheusTest do
  use ExUnit.Case
  alias CortexEx.{Prometheus, Recorder}

  @token String.duplicate("abcd", 10)
  @config [enabled: true, token: @token]

  setup do
    original = Application.fetch_env(:cortex_ex, :prometheus)

    on_exit(fn ->
      case original do
        {:ok, config} -> Application.put_env(:cortex_ex, :prometheus, config)
        :error -> Application.delete_env(:cortex_ex, :prometheus)
      end

      restart()
    end)

    :ok
  end

  defp restart do
    Supervisor.terminate_child(CortexEx.Supervisor, Recorder)
    Supervisor.restart_child(CortexEx.Supervisor, Recorder)
  end

  defp scrape(token \\ @token, method \\ :get) do
    Plug.Test.conn(method, "/cortex_ex/metrics")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> CortexEx.call([])
  end

  test "disabled by default, requires a dedicated token even without MCP auth" do
    refute scrape().halted
    assert :ets.whereis(Prometheus) == :undefined

    for config <- [[enabled: true], [enabled: true, token: "short"]] do
      Application.put_env(:cortex_ex, :prometheus, config)
      assert scrape().status == 404
    end

    Application.put_env(:cortex_ex, :prometheus, @config)
    assert scrape(@token, :post).status == 405
    assert scrape(String.duplicate("z", 40)).status == 401
    assert CortexEx.call(Plug.Test.conn(:get, "/cortex_ex/metrics"), []).status == 401
    assert scrape().resp_body =~ "cortex_ex_recorder_sample_fresh 0\n"
  end

  test "scrapes read the last periodic sample even while the recorder is suspended" do
    Application.put_env(:cortex_ex, :prometheus, @config)
    restart()
    assert scrape().resp_body =~ "cortex_ex_recorder_sample_fresh 0\n"
    assert %{samples: 0} = GenServer.call(Recorder, :status)
    GenServer.call(Recorder, :capture)
    assert scrape().resp_body =~ "cortex_ex_recorder_sample_fresh 0\n"
    assert %{samples: 1} = GenServer.call(Recorder, :start)
    :sys.suspend(Recorder)

    try do
      conn = scrape()
      assert conn.halted and conn.status == 200
      assert [type] = Plug.Conn.get_resp_header(conn, "content-type")
      assert type =~ "text/plain; version=0.0.4"
      assert conn.resp_body =~ "cortex_ex_recorder_sample_fresh 1\n"
      assert conn.resp_body =~ "cortex_ex_memory_bytes "
      assert conn.resp_body =~ "# TYPE cortex_ex_gc_collections_total counter\n"
      refute conn.resp_body =~ @token
      assert scrape().resp_body == conn.resp_body
    after
      :sys.resume(Recorder)
    end

    timer = :sys.get_state(Recorder).timer
    :erlang.cancel_timer(timer)
    send(Recorder, {:timeout, timer, :sample})
    assert %{samples: 2} = GenServer.call(Recorder, :status)
    assert scrape().resp_body =~ "cortex_ex_recorder_sample_fresh 1\n"
    GenServer.call(Recorder, :stop)
    refute scrape().resp_body =~ "cortex_ex_memory_bytes "
    restart()
    assert scrape().resp_body =~ "cortex_ex_recorder_sample_fresh 0\n"
  end

  defp sample(n) do
    rows =
      for i <- 1..n do
        %{
          name: "secret-#{i}",
          queue: "secret-#{i}",
          pid: "secret-#{i}",
          status: :queued,
          waiting: 2,
          ready: 0,
          messages_ready: 3,
          messages_unacknowledged: 4,
          consumers: 1,
          metrics: %{failed: 2, successful: 8}
        }
      end

    %{
      at: DateTime.utc_now(),
      sampled_processes: n,
      metrics: %{http_p95_ms: 325, memory_bytes: 12, unknown: 100},
      postgrex: %{pools: rows, omitted: 0},
      rabbitmq: %{status: :ok, queues: rows},
      broadway: %{status: :ok, pipelines: rows},
      ets_tables: rows,
      top_processes: rows,
      alerts: [:memory_growth, :memory_growth, "secret-#{n}", :unknown]
    }
  end

  defp series(text) do
    for line <- String.split(text, "\n", trim: true), not String.starts_with?(line, "#") do
      [name, value] = String.split(line, " ")
      assert {_, ""} = Float.parse(value)
      assert name =~ ~r/^cortex_ex_[a-z0-9_]+(\{(?:type|operation)="[a-z_]+"\})?$/
      name
    end
  end

  defp all_metrics do
    Map.new(
      ~w(memory_bytes binary_bytes ets_bytes process_bytes rss_bytes container_memory_bytes processes ports atoms run_queue max_mailbox telemetry_registrations gc_collections gc_reclaimed_bytes http_p95_ms)a,
      &{&1, 1}
    )
  end

  test "packaged rules and dashboard only reference exported metrics, known diagnostics and MCP tools" do
    priv = :code.priv_dir(:cortex_ex)
    rules = File.read!(Path.join(priv, "prometheus/alerts.yml"))
    dashboard = File.read!(Path.join(priv, "grafana/cortex_ex.json")) |> Jason.decode!()

    queries =
      for panel <- dashboard["panels"],
          target <- Map.get(panel, "targets", []),
          do: target["expr"]

    assert queries != []

    Application.put_env(:cortex_ex, :prometheus, operations: %{"demo" => {:job, "Demo"}})
    CortexEx.TelemetryTracker.record([:oban, :job, :stop], %{duration: 123}, %{worker: "Demo"})
    cache = :ets.new(:metrics, [])
    Prometheus.publish(cache, %{sample(1) | metrics: all_metrics()}, 0, 1000)
    [{:sample, _, body}] = :ets.lookup(cache, :sample)
    names = series(body)
    assert length(names) == 67
    metrics = MapSet.new(names, fn name -> hd(String.split(name, "{")) end)

    for query <- [rules | queries], [metric] <- Regex.scan(~r/cortex_ex_[a-z0-9_]+/, query) do
      assert metric in metrics
    end

    for [_, type] <- Regex.scan(~r/type="([a-z_]+)"/, rules) do
      assert ~s(cortex_ex_diagnostic_active{type="#{type}"}) in names
    end

    tools = MapSet.new(CortexEx.MCP.Tools.list_all(), & &1.name)
    hints = Regex.scan(~r/mcp_tools: "([^"]+)"/, rules)
    assert length(hints) == length(Regex.scan(~r/- alert: /, rules))
    for [_, list] <- hints, tool <- String.split(list, ", "), do: assert(tool in tools)
  end

  test "series stay bounded under churn, including unknown and repeated alerts" do
    full = sample(1000)
    metrics = all_metrics()
    body = Prometheus.render(%{full | metrics: metrics})
    names = series(body)
    assert length(names) == 62
    assert Enum.uniq(names) == names
    assert names == series(Prometheus.render(%{sample(1) | metrics: metrics, alerts: []}))
    refute body =~ ~r/secret|unknown/
    assert body =~ "cortex_ex_diagnostic_active{type=\"memory_growth\"} 1\n"
    assert body =~ "cortex_ex_diagnostic_active{type=\"pool_queue\"} 0\n"
    assert body =~ "cortex_ex_pool_queue_length 2000\n"
    assert body =~ "cortex_ex_rabbitmq_messages_ready 3000\n"
    assert body =~ "cortex_ex_broadway_failed_messages 2000\n"
    assert body =~ "# TYPE cortex_ex_broadway_failed_messages gauge"
    assert String.ends_with?(body, "\n")
  end

  test "omit missing measurements and report incomplete coverage" do
    sample = %{
      sample(1)
      | rabbitmq: %{status: :unavailable},
        postgrex: %{pools: [%{status: :unavailable}], omitted: 2}
    }

    body = Prometheus.render(sample)
    assert body =~ "cortex_ex_http_duration_p95_seconds 0.325\n"
    assert body =~ "cortex_ex_postgres_pools_unavailable 3\n"
    assert body =~ "cortex_ex_rabbitmq_complete 0\n"
    refute body =~ "cortex_ex_rabbitmq_messages_ready"
    refute body =~ "cortex_ex_pool_queue_length"
  end

  test "expired and malformed samples cannot leave stale diagnostics active" do
    Application.put_env(:cortex_ex, :prometheus, @config)
    table = :ets.new(Prometheus, [:named_table, :protected])
    now = System.monotonic_time(:millisecond)
    Prometheus.publish(table, sample(1), now - 4000, 1000)
    refute scrape().resp_body =~ "diagnostic_active"
    Prometheus.publish(table, sample(1), now, 1000)
    assert scrape().resp_body =~ "diagnostic_active"
    Prometheus.publish(table, %{}, now, 1000)
    refute scrape().resp_body =~ "diagnostic_active"
  end
end
