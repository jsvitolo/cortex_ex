defmodule CortexEx.PostgrexTest do
  use ExUnit.Case

  alias CortexEx.Diagnostics.Postgrex
  alias CortexEx.MCP.Tools

  @reader {:member, %{write: false, read_data: false}}

  defmodule Pool do
    def get_connection_metrics(:slow), do: Process.sleep(:infinity)
    def get_connection_metrics(:broken), do: raise("private-connection-details")

    def get_connection_metrics({ready, waiting}) do
      [%{source: {:pool, self()}, ready_conn_count: ready, checkout_queue_length: waiting}]
    end
  end

  test "readers can discover the tool, with no caller-supplied SQL or repo configuration" do
    tool = Enum.find(Tools.list_for(@reader), &(&1.name == "postgrex"))
    refute Map.has_key?(tool.inputSchema.properties, :server)

    assert Enum.find(Tools.list_for(:admin), &(&1.name == "postgrex")).inputSchema.properties.server

    assert {:error, {:forbidden, :read_data}} =
             Tools.call("postgrex", %{"server" => true}, @reader)

    assert {:error, "No matching" <> _} =
             Tools.call(
               "postgrex",
               %{"server" => true, "repo" => "missing"},
               {:member, %{write: false, read_data: true}}
             )

    for args <- [
          %{"server" => 1},
          %{"repo" => 1},
          %{"sql" => "select 1"},
          %{"url" => "postgres://example"},
          nil
        ] do
      assert {:error, _} = Tools.call("postgrex", args, @reader)
    end

    assert {:error, "No matching" <> _} =
             Tools.call("postgrex", %{"repo" => "Not.A.Running.Repo"}, @reader)
  end

  test "blocked and failed collectors leave other pools usable and never return exception details" do
    targets =
      for pid <- [{1, 0}, {0, 0}, {0, 1}, {0, 10}, :slow, :broken] do
        {"Repo", %{pid: pid, opts: [pool: Pool, pool_size: 10]}}
      end

    result = Postgrex.pools(targets)

    assert Enum.map(result.pools, & &1.status) == [
             :ok,
             :no_ready_connections,
             :queued,
             :queued,
             :unavailable,
             :unavailable
           ]

    refute Jason.encode!(result) =~ "private-connection-details"

    assert [{_, %{severity: :warning}}, {_, %{severity: :critical}}] =
             Postgrex.findings(result.pools)
  end

  test "holder projection omits protocol data and skips stale or ambiguous ownership" do
    alias CortexEx.Diagnostics.Postgrex.Owners
    pool = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pool, :kill) end)

    holders =
      for _ <- 1..2 do
        table = :ets.new(DBConnection.Holder, [:public, {:heir, pool, :test}])

        protocol = %{
          __struct__: Elixir.Postgrex.Protocol,
          connection_id: 42,
          connection_key: "sensitive-key",
          buffer: "sensitive-buffer"
        }

        :ets.insert(
          table,
          {:conn, self(), Elixir.Postgrex.Protocol, protocol, make_ref(), 0, nil, :ok}
        )

        table
      end

    rows = [%{pid: inspect(pool)}]
    assert [] = Owners.collect([%{pid: inspect(self())}], holders)
    assert [one, two] = Owners.collect(rows, holders)
    refute inspect(one) =~ "sensitive"
    refute Jason.encode!(Owners.attach(rows, [one])) =~ "sensitive"

    server = %{transactions: [%{backend_pid: 42, blocking_pids: [42]}]}

    assert %{transactions: [%{owner_pid: nil, blocking_owners: []}]} =
             Owners.correlate(server, [one, two])

    :ets.delete(one.table)
    :ets.insert(two.table, {:conn, :unknown_layout})
    assert [] = Owners.collect(rows, holders)
    assert %{transactions: [%{owner_pid: nil}]} = Owners.correlate(server, [one])
  end

  test "waiter details favor older checkouts and are bounded independently of queue counts" do
    alias CortexEx.Diagnostics.Postgrex.Callers
    table = :ets.new(DBConnection.ConnectionPool.Queue, [:ordered_set, :protected])
    now = System.monotonic_time(:millisecond)
    for n <- 1..51, do: :ets.insert(table, {{now - n * 100, n, {self(), make_ref()}}})
    :ets.insert(table, {{now, make_ref()}})
    rows = [%{pid: inspect(self()), waiting: 51}]
    assert [%{waiters: waiters, waiters_complete: false}] = Callers.attach(rows, [table])
    assert length(waiters) == 50
    assert hd(waiters).waiting_ms >= 5100
    assert Enum.all?(waiters, &(&1.pid == inspect(self())))
    assert [%{waiters: nil, waiters_complete: false}] = Callers.attach(rows, [])
    :ets.delete(table)
    assert [%{waiters: nil, waiters_complete: false}] = Callers.attach(rows, [table])
  end

  test "unavailable or expired checkout requests do not expose stale callers" do
    alias CortexEx.Diagnostics.Postgrex.Callers
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    table = :ets.new(DBConnection.ConnectionPool.Queue, [:ordered_set, :protected])
    :ets.insert(table, {{System.monotonic_time(:millisecond), 1, {pid, make_ref()}}})

    assert [%{waiters: [], waiters_complete: false}] =
             Callers.attach([%{pid: inspect(self()), waiting: 1}], [table])

    assert Callers.location(pid) == nil
  end

  test "reports omitted pools when the concurrency budget is exceeded" do
    targets = List.duplicate({"Repo", %{pid: {1, 0}, opts: [pool: Pool]}}, 35)
    assert %{omitted: 3, pools: pools} = Postgrex.pools(targets)
    assert length(pools) == 32
  end

  test "reports query truncation and classifies transactions independently of locks" do
    rows =
      [
        [10, "idle in transaction", "Client", 30_000, 5000, []],
        [11, "active", "Lock", 800, 500, [10]]
      ] ++ List.duplicate([12, "active", nil, 500, 400, []], 49)

    assert %{truncated: true, transactions: [idle, waiting | _] = items} =
             Postgrex.summarize(rows)

    assert length(items) == 50
    assert idle.flags == [:long_transaction, :idle_in_transaction]
    assert waiting.flags == [:lock_wait]
    assert waiting.blocking_pids == [10]
  end
end
