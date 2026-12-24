defmodule CortexEx.ObanDiagnoseTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools

  @reader {:member, %{write: false, read_data: false}}

  test "server diagnostics require data access and an exact target" do
    tool = Enum.find(Tools.list_for(@reader), &(&1.name == "oban_diagnose"))
    refute Map.has_key?(tool.inputSchema.properties, :server)

    assert {:error, {:forbidden, :read_data}} =
             Tools.call("oban_diagnose", %{"server" => true}, @reader)

    for args <- [
          [],
          %{"server" => true},
          %{"server" => true, "instance" => "Oban"},
          %{"server" => 1},
          %{"queue" => nil},
          %{"window_seconds" => 0},
          %{"limit" => 51},
          %{"sql" => "select 1"}
        ] do
      assert {:error, _} = Tools.call("oban_diagnose", args)
    end
  end
end

if System.get_env("CORTEX_TEST_POSTGRES_URL") do
  defmodule CortexEx.ObanIntegrationTest do
    use ExUnit.Case
    alias CortexEx.MCP.Tools
    alias CortexEx.{Recorder, TelemetryTracker}

    defmodule Repo do
      use Ecto.Repo, otp_app: :cortex_ex, adapter: Ecto.Adapters.Postgres
    end

    defmodule Install do
      use Ecto.Migration
      def up, do: Oban.Migrations.up(prefix: prefix())
    end

    defmodule Worker do
      use Oban.Worker, queue: :orders

      def perform(_) do
        send(CortexEx.ObanIntegrationTest, {:executing, self()})

        receive do
          :release -> :ok
        after
          5000 -> :ok
        end
      end
    end

    setup do
      Process.register(self(), __MODULE__)
      url = System.fetch_env!("CORTEX_TEST_POSTGRES_URL")
      start_supervised!({Repo, url: url, log: false})
      schemas = for _ <- 1..2, do: "cx_oban_#{System.unique_integer([:positive])}"

      on_exit(fn ->
        {:ok, pid} = Repo.start_link(url: url, log: false)
        for schema <- schemas, do: Repo.query!("DROP SCHEMA IF EXISTS #{schema} CASCADE")
        Supervisor.stop(pid)
        Supervisor.terminate_child(CortexEx.Supervisor, Recorder)
        Supervisor.restart_child(CortexEx.Supervisor, Recorder)
        TelemetryTracker.clear()
      end)

      for {schema, {name, paused}} <- Enum.zip(schemas, [{Paused, true}, {Active, false}]) do
        Repo.query!("CREATE SCHEMA #{schema}")
        :ok = Ecto.Migrator.up(Repo, 1, Install, prefix: schema, log: false)

        start_supervised!(
          {Oban,
           name: name,
           repo: Repo,
           prefix: schema,
           notifier: Oban.Notifiers.Isolated,
           peer: false,
           plugins: [],
           queues: [orders: [limit: 1, paused: paused]]}
        )
      end

      :ok
    end

    defp report(args) do
      assert {:ok, json} = Tools.call("oban_diagnose", args)
      refute json =~ "secret"
      refute json =~ "cx_oban_"
      refute json =~ "args"
      Jason.decode!(json)["queues"]
    end

    test "caps counts and excludes jobs that are not yet available" do
      now = DateTime.utc_now()

      rows =
        for state <- ["available", "retryable", "scheduled"], i <- 1..101 do
          %{
            queue: "orders",
            worker: "Demo",
            state: state,
            args: %{"key" => "secret"},
            scheduled_at: DateTime.add(now, -i, :second)
          }
        end

      Oban.Repo.insert_all(Oban.config(Paused), Oban.Job, rows)

      assert [%{"configured_limit" => 1, "server" => server}] =
               report(%{"instance" => inspect(Paused), "queue" => "orders", "server" => true})

      assert %{
               "available" => 100,
               "available_truncated" => true,
               "retryable" => 100,
               "retryable_truncated" => true
             } = server

      assert server["oldest_available_ms"] >= 101_000
    end

    test "separates producer, telemetry, history and database evidence across instances" do
      for name <- [Paused, Active], do: Oban.insert!(name, Worker.new(%{"token" => "secret"}))
      assert_receive {:executing, pid}, 2000
      TelemetryTracker.clear()

      for {name, ms, attempt} <- [{Paused, 10, 2}, {Active, 200, 1}] do
        TelemetryTracker.record(
          [:oban, :job, :stop],
          %{duration: System.convert_time_unit(ms, :millisecond, :native)},
          %{
            conf: Oban.config(name),
            queue: "orders",
            worker: "Demo",
            args: %{"token" => "secret"},
            attempt: attempt,
            state: :success
          }
        )
      end

      refute inspect(TelemetryTracker.get_metrics("oban.job")) =~ "secret"
      rows = Map.new(report(%{}), &{&1["instance"], &1})

      assert %{"status" => "paused", "workers" => [%{"p95_ms" => 10.0, "retry_attempts" => 1}]} =
               rows[inspect(Paused)]

      assert %{
               "status" => "saturated",
               "workers" => [%{"p95_ms" => 200.0, "retry_attempts" => 0}]
             } = rows[inspect(Active)]

      refute Map.has_key?(rows[inspect(Active)], "server")
      args = %{"instance" => inspect(Paused), "queue" => "orders", "server" => true}
      assert [%{"server" => %{"available" => 1, "oldest_available_ms" => age}}] = report(args)
      assert is_integer(age) and age >= 0

      assert [%{"server" => %{"available" => 0, "oldest_available_ms" => nil}}] =
               report(%{args | "instance" => inspect(Active)})

      GenServer.call(Recorder, :start)

      for _ <- 1..3 do
        timer = :sys.get_state(Recorder).timer
        :erlang.cancel_timer(timer)
        send(Recorder, {:timeout, timer, :sample})
      end

      history = GenServer.call(Recorder, {:history, 4})
      latest = List.last(history.samples).oban.queues

      assert Enum.all?(latest, fn q ->
               not Map.has_key?(q, :ids) and not Map.has_key?(q, :server)
             end)

      assert [%{"progress" => %{"no_progress_observed" => true, "unchanged_samples" => 4}}] =
               report(%{"instance" => inspect(Active)})

      assert [%{"progress" => nil}] = report(%{"instance" => inspect(Paused)})
      send(pid, :release)
      wait_idle(100)

      assert [%{"progress" => nil, "status" => "idle", "timed_attempts" => 2}] =
               report(%{"instance" => inspect(Active)})

      refute inspect(TelemetryTracker.get_metrics("oban.job")) =~ "secret"
    end

    defp wait_idle(0), do: flunk("worker did not finish")

    defp wait_idle(n) do
      unless Oban.check_queue(Active, queue: :orders).running == [] do
        Process.sleep(10)
        wait_idle(n - 1)
      end
    end
  end
end
