defmodule CortexEx.DiagnoseConclusionsTest do
  use ExUnit.Case

  setup do
    CortexEx.Diagnostics.Cache.clear()
  end

  alias CortexEx.Diagnostics.Conclusions
  alias CortexEx.{RequestTracker, ErrorTracker, TelemetryTracker, LoggerBackend}
  alias CortexEx.MCP.Tools

  @now ~U[2026-01-01 12:00:00Z]
  @findings [%{type: :mailbox_growth, evidence: %{pid: "#PID<0.12.0>", growth_per_second: 20}}]

  test "adjacent windows use nearest rank p95 and count only recent error occurrences" do
    previous = DateTime.add(@now, -60)
    requests = for i <- 1..20, do: %{timestamp: @now, endpoint: "POST", duration_ms: i * 20}

    data = %{
      requests: [%{endpoint: "POST", duration_ms: 100, timestamp: previous} | requests],
      errors:
        for(
          t <- [0, -1, -60, -120, 1],
          do: %{exception: "Timeout", timestamp: DateTime.add(@now, t)}
        ),
      oban: [
        %{queue: "full", paused: false, running: [1], limit: 1},
        %{queue: "idle", paused: false, running: [], limit: 1}
      ]
    }

    assert [result] = Conclusions.build(@findings, data, @now)
    assert [%{previous_p95_ms: 100, p95_ms: 380, count: 20}] = result.signals.requests
    assert [%{count: 2, previous_count: 1}] = result.signals.errors
    assert [%{queue: "full", running: 1}] = result.signals.oban
    assert [] = Conclusions.build([], data, @now)
  end

  test "no correlation for stale, unrelated or stable events" do
    data = %{
      logs: [%{pid: "other", timestamp: @now, level: :warning}],
      requests: [%{endpoint: "GET", duration_ms: 30, timestamp: @now}],
      errors: for(t <- [0, -60], do: %{exception: "Timeout", timestamp: DateTime.add(@now, t)}),
      telemetry: [%{source: :slow_queries, timestamp: DateTime.add(@now, -61), duration_ms: 300}]
    }

    assert [] = Conclusions.build(@findings, data, @now)
  end

  test "read-only MCP report connects a backlog to aggregate signals without payloads" do
    clear()
    on_exit(&clear/0)
    pid = backlog()

    conn =
      Plug.Test.conn(:post, "/secret-path?token=secret-token")
      |> Plug.Conn.put_private(:phoenix_controller, CheckoutController)
      |> Plug.Conn.put_private(:phoenix_action, :create)

    RequestTracker.track_request(conn, 850)

    for _ <- 1..2,
        do:
          ErrorTracker.log(
            %{level: :error, msg: {:string, "secret-error"}, meta: %{pid: pid}},
            %{}
          )

    LoggerBackend.log(%{level: :warning, msg: {:string, "secret-log"}, meta: %{pid: pid}}, %{})

    for {name, ms} <- [{[:ecto, :repo, :query], 120}, {[:phoenix, :endpoint, :stop], 650}] do
      TelemetryTracker.record(
        name,
        %{duration: System.convert_time_unit(ms, :millisecond, :native)},
        %{query: "secret-sql"}
      )
    end

    assert {:ok, json} =
             Tools.call(
               "diagnose",
               %{"quick" => true},
               {:member, %{write: false, read_data: false}}
             )

    refute json =~ "secret-"
    assert [result] = Jason.decode!(json)["conclusions"]
    assert Enum.any?(result["beam"], &(&1["pid"] == inspect(pid)))
    assert result["summary"] =~ "long_mailbox"
    assert result["summary"] =~ "CheckoutController.create"
    assert result["summary"] =~ "2 RuntimeError"
    signals = result["signals"]

    assert [%{"endpoint" => "POST CheckoutController.create", "p95_ms" => 850}] =
             signals["requests"]

    assert [%{"count" => 2, "exception" => "RuntimeError"}] = signals["errors"]
    assert [%{"pid" => log_pid}] = signals["logs"]
    assert log_pid == inspect(pid)
    assert signals["slow_queries"]["max_ms"] == 120
    assert signals["slow_requests"]["max_ms"] == 650
    clear()
    assert {:ok, json} = Tools.call("diagnose", %{"quick" => true})
    assert Jason.decode!(json)["conclusions"] == []
  end

  test "a busy tracker cannot block a BEAM report" do
    pid = backlog()
    :sys.suspend(RequestTracker)

    try do
      assert {:ok, json} = Tools.call("diagnose", %{"quick" => true})
      report = Jason.decode!(json)
      assert "requests" in report["unavailable_sources"]
      assert Enum.any?(report["findings"], &(&1["evidence"]["pid"] == inspect(pid)))
    after
      :sys.resume(RequestTracker)
    end
  end

  test "process evidence exposes only the source basename and line when available" do
    info = %{
      current_location: {Example, :wait, 1, [file: ~c"/private/app/example.ex", line: 42]},
      registered_name: [],
      memory: 10,
      message_queue_len: 101
    }

    vm = %{
      limits: Map.new([:atom_table, :process_count, :port_count], &{&1, %{used: 1, limit: 100}}),
      run_queue: 0,
      schedulers_online: 1
    }

    report = CortexEx.Diagnostics.report(vm, %{self() => info}, nil, 1)

    assert [
             %{
               evidence: %{
                 location: %{file: "example.ex", line: 42},
                 current_function: "{Example, :wait, 1}"
               }
             }
           ] = report.findings

    assert %{conclusions: [], unavailable_sources: []} = Conclusions.enrich(%{findings: []})
  end

  defp backlog do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    for _ <- 1..1000, do: send(pid, "secret-message")
    pid
  end

  defp clear do
    RequestTracker.clear_requests()
    ErrorTracker.clear_errors()
    LoggerBackend.clear_logs()
    TelemetryTracker.clear()
  end
end
