defmodule CortexEx.Diagnostics.Postgrex.Owners do
  @moduledoc false
  alias CortexEx.Diagnostics.Postgrex.Callers

  # DBConnection.Holder is private. Match only the known record layout and
  # project identifiers inside ETS, never copying the protocol state or key.
  @projection [
    {{:conn, :"$1", Postgrex.Protocol, %{__struct__: Postgrex.Protocol, connection_id: :"$2"},
      :"$3", :_, :_, :_}, [], [{{:"$1", :"$2", :"$3"}}]}
  ]
  @limit 100

  def collect(rows, tables) do
    pools = for %{pid: pid} <- rows, into: MapSet.new(), do: pid

    for table <- tables,
        :ets.info(table, :name) == DBConnection.Holder,
        pool = :ets.info(table, :heir),
        is_pid(pool),
        MapSet.member?(pools, inspect(pool)),
        entry = read(table, pool) do
      entry
    end
  end

  defp read(table, pool) do
    owner = :ets.info(table, :owner)

    with true <- is_pid(owner),
         [{connection, backend, lock}]
         when is_pid(connection) and is_integer(backend) and backend > 0 <-
           :ets.select(table, @projection),
         true <- :ets.info(table, :owner) == owner,
         true <- (owner == pool and is_nil(lock)) or (owner != pool and is_reference(lock)) do
      %{
        table: table,
        pool: pool,
        connection: connection,
        backend: backend,
        lock: lock,
        owner: owner
      }
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def attach(rows, entries) do
    by_pool = Enum.group_by(entries, &inspect(&1.pool))

    for row <- rows do
      matches = Map.get(by_pool, row[:pid], [])
      connections = matches |> Enum.sort_by(&(&1.owner == &1.pool)) |> Enum.take(@limit)

      Map.merge(row, %{
        connections: Enum.map(connections, &describe/1),
        mapped: length(matches),
        connections_truncated: length(matches) > @limit
      })
    end
  end

  defp describe(entry) do
    idle = entry.owner == entry.pool
    location = unless idle, do: Callers.location(entry.owner)
    stable = read(entry.table, entry.pool) == entry

    %{
      backend_pid: entry.backend,
      connection_pid: inspect(entry.connection),
      owner_pid: if(stable and not idle, do: inspect(entry.owner)),
      owner_location: if(stable, do: location),
      status:
        cond do
          not stable -> :changed
          idle -> :idle
          true -> :checked_out
        end
    }
  end

  # Recheck the same checkout token after SQL. Even a checkin and a second
  # checkout by the same PID invalidates an attribution across the query.
  def correlate(%{transactions: rows} = server, entries) do
    owners =
      for {backend, [entry]} <- Enum.group_by(entries, & &1.backend),
          entry.owner != entry.pool,
          read(entry.table, entry.pool) == entry,
          into: %{},
          do: {backend, inspect(entry.owner)}

    transactions =
      for row <- rows do
        blockers =
          for pid <- row.blocking_pids,
              owner = owners[pid],
              do: %{backend_pid: pid, owner_pid: owner}

        Map.merge(row, %{owner_pid: owners[row.backend_pid], blocking_owners: blockers})
      end

    %{server | transactions: transactions}
  end

  def correlate(server, _), do: server
end
