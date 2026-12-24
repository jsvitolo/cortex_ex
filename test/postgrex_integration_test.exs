if System.get_env("CORTEX_TEST_POSTGRES_URL") do
  defmodule CortexEx.PostgrexIntegrationTest do
    use ExUnit.Case
    alias CortexEx.MCP.Tools

    defmodule Repo do
      use Ecto.Repo, otp_app: :cortex_ex, adapter: Ecto.Adapters.Postgres
    end

    defp start_repo(opts) do
      start_supervised!(
        {Repo, [url: System.fetch_env!("CORTEX_TEST_POSTGRES_URL"), log: false] ++ opts}
      )

      Repo.query!("SELECT 1")
    end

    defp report(server \\ false) do
      assert {:ok, json} = Tools.call("postgrex", %{"server" => server, "repo" => inspect(Repo)})
      refute json =~ "pg_advisory"
      refute json =~ "postgres://"
      Jason.decode!(json)
    end

    defp eventually(fun, n \\ 50)
    defp eventually(fun, 0), do: assert(fun.())

    defp eventually(fun, n) do
      if result = fun.() do
        result
      else
        Process.sleep(20)
        eventually(fun, n - 1)
      end
    end

    defp standalone(size) do
      opts = Ecto.Repo.Supervisor.parse_url(System.fetch_env!("CORTEX_TEST_POSTGRES_URL"))

      pid =
        start_supervised!({Postgrex, Keyword.merge(opts, pool_size: size, idle_interval: 100)})

      Postgrex.query!(pid, "SELECT 1", [])
      pid
    end

    defp direct(pid, server) do
      args = %{"repo" => "postgrex:" <> inspect(pid), "server" => server}

      assert {:ok, json} =
               Tools.call("postgrex", args, {:member, %{write: false, read_data: server}})

      refute json =~ "pg_advisory"
      refute json =~ "postgres://"
      Jason.decode!(json)
    end

    test "standalone pools coexist with partitioned Ecto without duplicate connections" do
      start_repo(pool_count: 2, pool_size: 2)
      pid = standalone(1)

      eventually(fn ->
        {:ok, json} = Tools.call("postgrex", %{})
        pools = Jason.decode!(json)["pools"]
        length(pools) == 3 and Enum.sum(Enum.map(pools, & &1["mapped"])) == 5
      end)

      {:ok, json} = Tools.call("postgrex", %{})
      pools = Jason.decode!(json)["pools"]
      assert length(Enum.uniq_by(pools, & &1["pid"])) == 3

      assert length(Enum.uniq_by(Enum.flat_map(pools, & &1["connections"]), & &1["backend_pid"])) ==
               5

      assert [pool] = direct(pid, false)["pools"]
      assert %{"source" => "standalone", "pool_size" => 1, "ready" => 1} = pool
      assert {:error, "Select one" <> _} = Tools.call("postgrex", %{"server" => true})
      CortexEx.Diagnostics.Cache.clear()
      on_exit(&CortexEx.Diagnostics.Cache.clear/0)
      assert {:ok, json} = Tools.call("diagnose", %{"quick" => true})
      assert Enum.any?(Jason.decode!(json)["postgrex"]["pools"], &(&1["pid"] == inspect(pid)))
    end

    test "the sandbox inner pool cannot be selected independently" do
      start_repo(pool_size: 1, pool: Ecto.Adapters.SQL.Sandbox)
      assert {:ok, json} = Tools.call("postgrex", %{})
      assert [%{"source" => "ecto", "pid" => pid}] = Jason.decode!(json)["pools"]

      assert {:error, "No matching" <> _} =
               Tools.call("postgrex", %{"repo" => "postgrex:" <> pid, "server" => true})
    end

    test "a saturated standalone pool keeps local owners and waiters without queuing diagnostics" do
      pool = standalone(1)
      parent = self()

      owner =
        Task.async(fn ->
          Postgrex.transaction(pool, fn _ ->
            send(parent, :holding)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :holding, 1000
      waiter = Task.async(fn -> Postgrex.query!(pool, "SELECT 1", []) end)
      eventually(fn -> hd(direct(pool, false)["pools"])["waiting"] == 1 end)
      result = direct(pool, true)
      assert result["server"]["status"] == "unavailable"
      assert [row] = result["pools"]
      assert [connection] = row["connections"]
      assert connection["owner_pid"] == inspect(owner.pid)
      assert [request] = row["waiters"]
      assert request["pid"] == inspect(waiter.pid)
      send(owner.pid, :release)
      Task.await(owner)
      Task.await(waiter)
    end

    test "standalone transactions and blockers are attributed within the selected pool" do
      pool = standalone(3)
      parent = self()
      key = System.unique_integer([:positive])
      sql = "SELECT pg_backend_pid(), pg_advisory_xact_lock($1)"

      owner =
        Task.async(fn ->
          Postgrex.transaction(pool, fn conn ->
            [[backend, _]] = Postgrex.query!(conn, sql, [key]).rows
            send(parent, {:locked, backend})
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive {:locked, backend}, 1000
      waiter = Task.async(fn -> Postgrex.query!(pool, sql, [key]) end)

      eventually(fn ->
        rows = direct(pool, true)["server"]["transactions"] || []

        Enum.any?(rows, fn row ->
          row["owner_pid"] == inspect(waiter.pid) and
            row["blocking_owners"] == [
              %{"owner_pid" => inspect(owner.pid), "backend_pid" => backend}
            ]
        end)
      end)

      send(owner.pid, :release)
      Task.await(owner)
      Task.await(waiter)
    end

    test "standalone history observes a backend change on the same connection process" do
      pool = standalone(1)
      recorder = CortexEx.Recorder

      on_exit(fn ->
        Supervisor.terminate_child(CortexEx.Supervisor, recorder)
        Supervisor.restart_child(CortexEx.Supervisor, recorder)
      end)

      [[backend]] = Postgrex.query!(pool, "SELECT pg_backend_pid()", []).rows
      GenServer.call(recorder, :start)
      :ok = DBConnection.disconnect_all(pool, 0)

      eventually(fn ->
        match?(
          {:ok, %{rows: [[id]]}} when id != backend,
          Postgrex.query(pool, "SELECT pg_backend_pid()", [])
        )
      end)

      timer = :sys.get_state(recorder).timer
      :erlang.cancel_timer(timer)
      send(recorder, {:timeout, timer, :sample})
      assert {:ok, json} = Tools.call("history", %{"repo" => "postgrex:" <> inspect(pool)})
      assert [%{"observed_reconnects" => 1}] = Jason.decode!(json)["pool_summary"]
      refute json =~ "backend_pid"
    end

    test "reports each partition of the running repo" do
      start_repo(pool_count: 2, pool_size: 2)
      eventually(fn -> Enum.map(report()["pools"], & &1["ready"]) == [2, 2] end)
      pools = report()["pools"]
      assert Enum.all?(pools, &(&1["mapped"] == 2))
      connections = Enum.flat_map(pools, & &1["connections"])
      assert length(Enum.uniq_by(connections, & &1["backend_pid"])) == 4
      assert Enum.all?(connections, &(&1["owner_pid"] == nil and &1["status"] == "idle"))
    end

    test "a queued checkout is visible in diagnose and the optional query fails fast" do
      start_repo(pool_size: 1)
      parent = self()

      owner =
        Task.async(fn ->
          Repo.checkout(fn ->
            send(parent, :holding)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :holding, 1000

      waiter =
        Task.async(fn ->
          result = Repo.query!("SELECT 1")
          send(parent, :checked_out)
          result
        end)

      eventually(fn -> hd(report()["pools"])["waiting"] == 1 end)
      CortexEx.Diagnostics.Cache.clear()
      on_exit(&CortexEx.Diagnostics.Cache.clear/0)
      assert {:ok, json} = Tools.call("diagnose", %{"quick" => true})
      assert Enum.any?(Jason.decode!(json)["findings"], &(&1["type"] == "pool_queue"))
      saturated = report(true)
      assert saturated["server"]["status"] == "unavailable"
      assert [connection] = hd(saturated["pools"])["connections"]
      assert connection["owner_pid"] == inspect(owner.pid)
      assert connection["status"] == "checked_out"
      assert connection["owner_location"]["file"] == "postgrex_integration_test.exs"
      assert connection["owner_location"]["line"] > 0
      assert [request] = hd(saturated["pools"])["waiters"]
      assert request["pid"] == inspect(waiter.pid)
      assert request["waiting_ms"] >= 0
      assert request["location"]["file"] == "postgrex_integration_test.exs"
      assert hd(saturated["pools"])["waiters_complete"]
      assert_recorded_queue(owner.pid, waiter.pid)
      send(owner.pid, :release)
      Task.await(owner)
      Task.await(waiter)
      eventually(fn -> hd(report()["pools"])["ready"] == 1 end)
      assert [idle] = hd(report()["pools"])["connections"]
      assert hd(report()["pools"])["waiters"] == []
      assert idle["owner_location"] == nil
      assert idle["owner_pid"] == nil
      assert idle["backend_pid"] == connection["backend_pid"]
    end

    defp assert_recorded_queue(owner, waiter) do
      recorder = CortexEx.Recorder

      on_exit(fn ->
        Supervisor.terminate_child(CortexEx.Supervisor, recorder)
        Supervisor.restart_child(CortexEx.Supervisor, recorder)
      end)

      GenServer.call(recorder, :start)
      ref = :gen_server.send_request(recorder, {:wait, 1000})

      for _ <- 1..3 do
        timer = :sys.get_state(recorder).timer
        :erlang.cancel_timer(timer)
        send(recorder, {:timeout, timer, :sample})
      end

      assert {:reply, %{status: :problem, alerts: alerts}} =
               :gen_server.receive_response(ref, 1500)

      assert :pool_saturation in alerts
      history = GenServer.call(recorder, {:history, 4})

      assert Enum.all?(history.samples, fn s ->
               :pool_queue in s.alerts and match?([%{waiting: 1, ready: 0}], s.postgrex.pools)
             end)

      assert Enum.any?(history.trend.trends, &(&1.type == :pool_saturation))

      for s <- history.samples do
        data = Jason.encode!(s.postgrex)
        refute data =~ inspect(owner)
        refute data =~ inspect(waiter)
        refute data =~ "location"
      end

      GenServer.call(recorder, :stop)
      reader = {:member, %{write: false, read_data: false}}
      args = %{"repo" => inspect(Repo), "partition" => 0, "limit" => 4}
      assert {:ok, json} = Tools.call("history", args, reader)

      assert %{
               "running" => false,
               "pool_summary" => [
                 %{"measured_samples" => 4, "saturated_samples" => 4, "peak_waiting" => 1}
               ],
               "trend" => %{"pool_deltas" => [%{"waiting_delta" => 0}]}
             } = Jason.decode!(json)
    end

    test "a second checkout by the same caller cannot inherit a transaction attribution" do
      alias CortexEx.Diagnostics.Postgrex.Owners

      start_repo(pool_size: 1)
      [pool] = report()["pools"]

      [entry] =
        Repo.checkout(fn ->
          Owners.collect([%{pid: pool["pid"]}], :ets.all())
        end)

      Repo.checkout(fn ->
        [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
        assert backend == entry.backend
        assert entry.owner == self()
        server = %{transactions: [%{backend_pid: backend, blocking_pids: []}]}
        assert %{transactions: [%{owner_pid: nil}]} = Owners.correlate(server, [entry])
        assert [current] = Owners.collect([%{pid: pool["pid"]}], :ets.all())
        assert %{transactions: [%{owner_pid: pid}]} = Owners.correlate(server, [current])
        assert pid == inspect(self())
      end)
    end

    test "identifies a real blocking backend, idle transaction and lock waiter" do
      start_repo(pool_size: 3)
      parent = self()
      key = System.unique_integer([:positive])
      sql = "SELECT pg_backend_pid(), pg_advisory_xact_lock($1)"

      owner =
        Task.async(fn ->
          Repo.transaction(fn ->
            [[pid, _]] = Repo.query!(sql, [key]).rows
            send(parent, {:holding, pid})
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive {:holding, pid}, 1000
      waiter = Task.async(fn -> Repo.transaction(fn -> Repo.query!(sql, [key]) end) end)

      eventually(fn ->
        rows = report(true)["server"]["transactions"] || []

        Enum.any?(rows, &(&1["backend_pid"] == pid and "idle_in_transaction" in &1["flags"])) and
          Enum.any?(rows, &(pid in &1["blocking_pids"] and "lock_wait" in &1["flags"]))
      end)

      rows = report(true)["server"]["transactions"]
      blocker = Enum.find(rows, &(&1["backend_pid"] == pid))
      blocked = Enum.find(rows, &(pid in &1["blocking_pids"]))
      assert blocker["owner_pid"] == inspect(owner.pid)
      assert blocked["owner_pid"] == inspect(waiter.pid)

      assert blocked["blocking_owners"] == [
               %{"backend_pid" => pid, "owner_pid" => inspect(owner.pid)}
             ]

      send(owner.pid, :release)
      Task.await(owner)
      Task.await(waiter)
    end
  end
end
