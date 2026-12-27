defmodule CortexEx.MnesiaTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  alias CortexEx.Diagnostics.Mnesia

  # Mix prunes unused OTP applications from the test code path.
  @compile {:no_warn_undefined, :mnesia}
  @reader {:member, %{write: false, read_data: false, intrusive: false}}
  @table :secret_table
  @key "secret_key"

  defp report(name \\ "mnesia", args \\ %{}) do
    assert {:ok, json} = Tools.call(name, args, @reader)
    refute json =~ "secret"
    Jason.decode!(json)
  end

  defp start_db(dir) do
    refute Process.whereis(:mnesia_sup)

    unless Code.ensure_loaded?(:mnesia) do
      [path] = Path.wildcard(Path.join(to_string(:code.lib_dir()), "mnesia-*/ebin"))
      true = Code.append_path(path)
      on_exit(fn -> Code.delete_path(path) end)
    end

    previous = Application.fetch_env(:mnesia, :dir)
    Application.put_env(:mnesia, :dir, String.to_charlist(dir))

    on_exit(fn ->
      Application.stop(:mnesia)

      case previous do
        {:ok, value} -> Application.put_env(:mnesia, :dir, value)
        :error -> Application.delete_env(:mnesia, :dir)
      end
    end)

    :ok = :mnesia.start()
    {:atomic, :ok} = :mnesia.create_table(@table, attributes: [:id, :value], ram_copies: [node()])
    :ok = :mnesia.dirty_write({@table, @key, "secret_value"})
  end

  defp await_wait(0), do: flunk("no lock wait observed")

  defp await_wait(n) do
    if :ets.info(:mnesia_lock_queue, :size) == 0 do
      Process.sleep(5)
      await_wait(n - 1)
    end
  end

  test "no implicit database startup and no table or key parameters" do
    assert %{"status" => "unavailable"} = report()
    assert %{"status" => "unavailable"} = report("run_check", %{"check" => "mnesia"})
    assert {:error, _} = Tools.call("mnesia", %{"key" => @key}, @reader)
    refute Process.whereis(:mnesia_sup)
  end

  defp contend(key) do
    parent = self()

    waiter =
      Task.async(fn ->
        :mnesia.transaction(fn ->
          send(parent, :ready)

          receive do
            :read -> :mnesia.read(@table, key, :read)
          after
            5000 -> :mnesia.abort(:timeout)
          end
        end)
      end)

    assert_receive :ready, 1000

    holder =
      Task.async(fn ->
        :mnesia.transaction(fn ->
          :mnesia.read(@table, key, :write)
          send(parent, :held)

          receive do
            :release -> :ok
          after
            5000 -> :mnesia.abort(:timeout)
          end
        end)
      end)

    assert_receive :held, 1000
    send(waiter.pid, :read)
    await_wait(200)
    {holder, waiter}
  end

  @tag tmp_dir: true
  test "oversized lock metadata preserves counts and skips blocker lookup", %{tmp_dir: dir} do
    start_db(dir)
    {holder, waiter} = contend(List.duplicate(42, 55_000))

    assert %{
             "status" => "partial",
             "locks" => %{"queued" => 1, "complete" => false, "blockers" => []}
           } = report()

    send(holder.pid, :release)
    assert {:atomic, :ok} = Task.await(holder)
    assert {:atomic, []} = Task.await(waiter)
  end

  @tag tmp_dir: true
  test "maps an older transaction waiting for a younger holder without exposing records", %{
    tmp_dir: dir
  } do
    start_db(dir)
    {holder, waiter} = contend(@key)
    blocker = inspect(holder.pid)
    waiting = inspect(waiter.pid)

    assert %{
             "status" => "ok",
             "locks" => %{
               "queued" => 1,
               "blockers" => [%{"pid" => ^blocker, "waiter_pids" => [^waiting]}]
             },
             "tables" => %{
               "checked" => 1,
               "ram_copies" => 1,
               "missing_copies" => 0,
               "unreadable" => 0
             },
             "nodes" => %{"configured" => 1, "unavailable" => 0}
           } = report()

    assert %{"findings" => [%{"type" => "mnesia_lock_wait"}]} =
             report("run_check", %{"check" => "mnesia"})

    send(holder.pid, :release)
    assert {:atomic, :ok} = Task.await(holder)
    assert {:atomic, [{@table, @key, "secret_value"}]} = Task.await(waiter)
    assert {:aborted, :expected} = :mnesia.transaction(fn -> :mnesia.abort(:expected) end)

    assert %{
             "locks" => %{"queued" => 0},
             "transactions" => %{
               "commits" => commits,
               "failures" => failures,
               "restarts" => restarts
             }
           } = report()

    assert commits >= 2 and failures >= 1 and is_integer(restarts)
  end

  test "reports degraded copies and escalates unreadable tables" do
    state = %{
      locks: %{queued: 0},
      nodes: %{unavailable: 1},
      tables: %{missing_copies: 1, unreadable: 0}
    }

    assert [{_, %{type: :mnesia_availability, severity: :warning}}] = Mnesia.findings(state)
    assert [{_, %{severity: :critical}}] = Mnesia.findings(put_in(state.tables.unreadable, 1))
  end
end
