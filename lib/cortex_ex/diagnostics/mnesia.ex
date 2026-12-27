defmodule CortexEx.Diagnostics.Mnesia do
  @moduledoc false
  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.Bounded

  @compile {:no_warn_undefined, :mnesia}
  @max_tables 256
  @max_waits 1000
  @max_words 100_000

  def snapshot do
    version = Application.spec(:mnesia, :vsn)

    result =
      if version && Process.whereis(:mnesia_locker) do
        case Bounded.run(&collect/0) do
          %{status: reason} when reason in [:timeout, :interrupted] ->
            %{status: :unavailable, reason: reason}

          snapshot ->
            snapshot
        end
      else
        %{status: :unavailable}
      end

    Map.put(result, :version, if(version, do: to_string(version)))
  end

  defp collect do
    if :mnesia.system_info(:is_running) == :yes do
      configured = :mnesia.system_info(:db_nodes)
      running = :mnesia.system_info(:running_db_nodes)
      tables = replicas(:mnesia.system_info(:tables) -- [:schema])
      locks = locks()

      %{
        status: if(tables.checked == tables.total and locks.complete, do: :ok, else: :partial),
        nodes: %{
          configured: length(configured),
          running: length(running),
          unavailable: length(configured -- running)
        },
        transactions: %{
          commits: :mnesia.system_info(:transaction_commits),
          failures: :mnesia.system_info(:transaction_failures),
          restarts: :mnesia.system_info(:transaction_restarts)
        },
        tables: tables,
        locks: locks
      }
    else
      %{status: :unavailable}
    end
  end

  defp replicas(tables) do
    initial = %{
      total: length(tables),
      checked: 0,
      ram_copies: 0,
      disc_copies: 0,
      disc_only_copies: 0,
      missing_copies: 0,
      unreadable: 0
    }

    tables |> Enum.take(@max_tables) |> Enum.reduce(initial, &table/2)
  end

  defp table(tab, acc) do
    ram = :mnesia.table_info(tab, :ram_copies)
    disc = :mnesia.table_info(tab, :disc_copies)
    only = :mnesia.table_info(tab, :disc_only_copies)
    expected = ram ++ disc ++ only
    # Local-content tables intentionally do not replicate between nodes.
    replicas =
      if :mnesia.table_info(tab, :local_content),
        do: Enum.filter(expected, &(&1 == node())),
        else: expected

    missing = replicas -- :mnesia.table_info(tab, :active_replicas)
    unreadable = replicas != [] and :mnesia.table_info(tab, :where_to_read) == :nowhere

    %{
      acc
      | checked: acc.checked + 1,
        ram_copies: acc.ram_copies + length(ram),
        disc_copies: acc.disc_copies + length(disc),
        disc_only_copies: acc.disc_only_copies + length(only),
        missing_copies: acc.missing_copies + length(missing),
        unreadable: acc.unreadable + if(unreadable, do: 1, else: 0)
    }
  catch
    # A table may disappear while the snapshot is in progress.
    _, _ -> acc
  end

  defp locks do
    held = :ets.info(:mnesia_held_locks, :size)
    queued = :ets.info(:mnesia_lock_queue, :size)
    words = :ets.info(:mnesia_lock_queue, :memory)
    base = %{held: count(held), queued: count(queued), complete: false, blockers: []}

    # system_info returns the entire queue, including object IDs. Avoid that
    # request under heavy contention. Never enumerate the held-lock table.
    cond do
      queued == 0 ->
        %{base | complete: is_integer(held)}

      queued in 1..@max_waits and is_integer(words) and words <= @max_words ->
        waits = :mnesia.system_info(:lock_queue)

        pairs =
          for {_, _, _, {:tid, _, waiter}, {:tid, _, blocker}} <- waits,
              is_pid(waiter) and is_pid(blocker),
              do: {blocker, waiter}

        groups = Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))

        blockers =
          groups
          |> Enum.sort_by(fn {_, pids} -> -length(pids) end)
          |> Enum.take(10)
          |> Enum.map(fn {pid, pids} ->
            %{
              pid: inspect(pid),
              waits: length(pids),
              waiter_pids: pids |> Enum.uniq() |> Enum.take(5) |> Enum.map(&inspect/1)
            }
          end)

        %{
          base
          | queued: length(waits),
            blockers: blockers,
            complete:
              is_integer(held) and length(pairs) == length(waits) and
                map_size(groups) <= 10 and
                Enum.all?(blockers, &(&1.waits <= 5))
        }

      true ->
        base
    end
  end

  defp count(n) when is_integer(n), do: n
  defp count(_), do: nil

  def findings(%{locks: locks, nodes: nodes, tables: tables}) do
    waits =
      if is_integer(locks.queued) and locks.queued > 0 do
        [
          Diagnostics.finding(
            :mnesia_lock_wait,
            false,
            %{queued: locks.queued, held: locks.held, top_blocker: List.first(locks.blockers)},
            "Inspect the blocking transaction and shorten its lock scope.",
            locks.queued
          )
        ]
      else
        []
      end

    if nodes.unavailable > 0 or tables.missing_copies > 0 or tables.unreadable > 0 do
      [
        Diagnostics.finding(
          :mnesia_availability,
          tables.unreadable > 0,
          %{
            unavailable_nodes: nodes.unavailable,
            missing_copies: tables.missing_copies,
            unreadable_tables: tables.unreadable
          },
          "Check Mnesia node connectivity and replica loading before retrying transactions.",
          max(1, tables.missing_copies)
        )
        | waits
      ]
    else
      waits
    end
  end

  def findings(_), do: []
end
