defmodule CortexEx.IncidentArchiveTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  alias CortexEx.Recorder.Archive

  @reader {:member, %{read_data: false, write: false, intrusive: false}}
  @data {:member, %{read_data: true, write: false, intrusive: false}}

  test "no database work by default, strict filtering and separate evidence access" do
    assert Archive.status() == %{enabled: false}

    assert {:error, "Incident persistence disabled"} =
             Tools.call("incident_history", %{}, @reader)

    assert {:error, {:forbidden, :read_data}} = Tools.call("incident_snapshot", %{}, @reader)
    assert {:error, _} = Tools.call("incident_snapshot", %{"id" => "invalid"}, @data)

    for invalid <- [
          %{"since" => "2022"},
          %{"kind" => "unknown"},
          %{"limit" => 61},
          %{"node" => ""},
          %{"version" => false},
          %{"id" => "sample"},
          %{"since" => "2026-01-01T00:00:00Z", "before" => "2025-01-01T00:00:00Z"}
        ] do
      assert {:error, reason} = Tools.call("incident_history", invalid, @reader)
      assert reason =~ "Invalid"
    end
  end
end

if System.get_env("CORTEX_TEST_POSTGRES_URL") do
  defmodule CortexEx.IncidentPostgresTest do
    use ExUnit.Case
    alias CortexEx.MCP.Tools
    alias CortexEx.Recorder
    alias CortexEx.Recorder.Archive

    defmodule Repo do
      use Ecto.Repo, otp_app: :cortex_ex, adapter: Ecto.Adapters.Postgres
    end

    defmodule Install do
      use Ecto.Migration
      def up, do: CortexEx.Migration.up()
    end

    setup do
      schema = "cx_archive_#{System.unique_integer([:positive])}"
      url = System.fetch_env!("CORTEX_TEST_POSTGRES_URL")
      repo = {Repo, url: url, log: false}
      start_supervised!(repo)
      Repo.query!("CREATE SCHEMA #{schema}")

      on_exit(fn ->
        {:ok, pid} = Repo.start_link(url: url, log: false)
        Repo.query!("DROP SCHEMA #{schema} CASCADE")
        Supervisor.stop(pid)
        restart_recorder()
      end)

      :ok = Ecto.Migrator.up(Repo, 5, Install, prefix: schema, log: false)
      start_supervised!({Task.Supervisor, name: Archive.Tasks})

      opts = [
        enabled: true,
        repo: Repo,
        prefix: schema,
        node: "api-a",
        version: "r1",
        flush_interval_ms: 60_000,
        capacity: 2,
        batch_size: 2
      ]

      %{opts: opts, repo: repo, table: "#{schema}.cortex_ex_incidents"}
    end

    defp restart_recorder do
      :ok = Supervisor.terminate_child(CortexEx.Supervisor, Recorder)
      {:ok, _} = Supervisor.restart_child(CortexEx.Supervisor, Recorder)
    end

    defp sample do
      %{
        at: DateTime.utc_now(),
        alerts: [:long_mailbox],
        supervisor_restarts: %{terminations: 2, child: "secret"},
        sampled_processes: 3,
        metrics: %{memory_bytes: 123, password: "secret"},
        top_processes: [%{message_queue_len: 123, name: "secret"}],
        top_heaps: [],
        top_reductions: [],
        ets_tables: [%{size: 45, name: "secret"}],
        postgrex: %{pools: []},
        rabbitmq: %{queues: [%{name: "secret", messages_ready: 20}]},
        broadway: %{pipelines: []},
        trends: [%{type: :memory_growth, values: [1, 2, 3, 4], delta: 3, name: "secret"}]
      }
    end

    defp flush do
      send(Archive, :tick)
      # Synchronize with the result message without assuming a database latency.
      Enum.reduce_while(1..200, nil, fn _, _ ->
        if :sys.get_state(Archive).task == nil do
          {:halt, Archive.status()}
        else
          Process.sleep(10)
          {:cont, nil}
        end
      end)
    end

    defp call(name, args) do
      assert {:ok, json} = Tools.call(name, args)
      Jason.decode!(json)
    end

    defp history(args \\ %{}), do: call("incident_history", args)["samples"]

    test "real recorder opens an incident once and evidence survives recorder and writer restarts",
         %{opts: opts} do
      start_supervised!({Archive, opts})
      restart_recorder()
      worker = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(worker, :kill) end)
      for _ <- 1..150, do: send(worker, :message)
      call("record", %{"action" => "start"})
      timer = :sys.get_state(Recorder).timer
      :erlang.cancel_timer(timer)
      send(Recorder, {:timeout, timer, :sample})
      call("record", %{"action" => "stop"})
      assert %{saved: 1, queued: 0} = flush()
      restart_recorder()
      stop_supervised!(Archive)
      start_supervised!({Archive, Keyword.put(opts, :version, "r2")})
      assert [%{"id" => id, "version" => "r1", "summary" => summary} = entry] = history()
      assert "long_mailbox" in summary["new_alerts"]
      refute Map.has_key?(entry, "evidence")
      assert history(%{"version" => "r2"}) == []
      detail = call("incident_snapshot", %{"id" => id})
      assert Enum.any?(detail["evidence"]["mailboxes"], &(&1["message_queue_len"] >= 150))

      assert {:error, "Archived sample not found"} =
               Tools.call("incident_snapshot", %{"id" => id, "node" => "api-b"})

      assert call("history", %{})["samples"] == []
    end

    test "separate retention, version, time and node filters, sanitized batches and automatic cleanup",
         %{opts: opts, table: table} do
      start_supervised!({Archive, Keyword.put(opts, :snapshots, true)})
      row = sample()
      Archive.capture(row, nil)
      Archive.capture(%{row | at: DateTime.add(row.at, 1, :second)}, row)
      assert %{saved: 2, failures: 0} = flush()

      assert [[1], [30]] =
               Repo.query!(
                 "SELECT extract(day from expires_at - captured_at)::int FROM #{table} ORDER BY 1"
               ).rows

      assert [%{"kind" => "incident", "id" => id}] =
               history(%{"since" => DateTime.to_iso8601(row.at)})

      assert [] = history(%{"before" => DateTime.to_iso8601(row.at)})
      assert [%{"kind" => "snapshot"}] = history(%{"kind" => "all", "limit" => 1})
      assert [] = history(%{"node" => "api-b"})
      detail = call("incident_snapshot", %{"id" => id})
      refute inspect(detail) =~ "secret"
      assert detail["evidence"]["supervisor_restarts"] == %{"terminations" => 2}
      assert [%{"messages_ready" => 20}] = detail["evidence"]["queues"]

      Repo.query!(
        "UPDATE #{table} SET expires_at = now() - interval '1 hour' WHERE kind = 'incident'"
      )

      assert [] == history()
      assert {:error, _} = Tools.call("incident_snapshot", %{"id" => id})
      stop_supervised!(Archive)
      start_supervised!({Archive, Keyword.put(opts, :node, "api-b")})
      Archive.capture(row, nil)
      assert %{saved: 1, failures: 0} = flush()
      assert [%{"node" => "api-b"}] = history()
      assert [%{"kind" => "snapshot"}] = history(%{"node" => "api-a", "kind" => "all"})
      assert [[2]] = Repo.query!("SELECT count(*) FROM #{table}").rows
    end

    test "orderly shutdown drains pending evidence and keeps the preceding sample", %{opts: opts} do
      start_supervised!({Archive, opts})
      row = sample()

      previous = %{
        row
        | at: DateTime.add(row.at, -10, :second),
          alerts: [],
          metrics: %{memory_bytes: 42, params: "secret"}
      }

      Archive.capture(row, previous)
      assert %{queued: 1} = Archive.status()
      stop_supervised!(Archive)
      start_supervised!({Archive, opts})
      assert [%{"id" => id}] = history()
      result = call("incident_snapshot", %{"id" => id})
      assert result["evidence"]["previous"]["metrics"] == %{"memory_bytes" => 42}
      refute inspect(result) =~ "secret"
    end

    test "database outage leaves the recorder available, drops overflow and retries without duplicates",
         %{opts: opts, repo: repo, table: table} do
      start_supervised!({Archive, opts})
      stop_supervised!(Repo)
      for _ <- 1..3, do: Archive.capture(sample(), nil)
      assert %{queued: 2, dropped: 1, failures: 1, last_error: :write_failed} = flush()
      assert {:error, "Incident storage unavailable"} = Tools.call("incident_history", %{})
      assert %{"sample" => _} = call("record", %{"action" => "capture"})
      start_supervised!(repo)
      state = :sys.get_state(Archive)
      # Simulate a commit whose acknowledgement was lost.
      CortexEx.Recorder.IncidentStore.write(state.config, :queue.to_list(state.pending))
      assert %{queued: 0, saved: 2, last_error: nil} = flush()
      assert [[2]] = Repo.query!("SELECT count(*) FROM #{table}").rows
    end
  end
end
