defmodule CortexEx.Diagnostics.Postgrex do
  @moduledoc false

  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.Postgrex.{Callers, Discovery, Owners}

  @max_pools 32
  @query """
  SELECT pid, state, wait_event_type,
         (extract(epoch FROM (statement_timestamp() - xact_start)) * 1000)::bigint,
         (extract(epoch FROM (statement_timestamp() - state_change)) * 1000)::bigint,
         CASE WHEN wait_event_type = 'Lock' THEN pg_catalog.pg_blocking_pids(pid)
              ELSE ARRAY[]::integer[] END
  FROM pg_catalog.pg_stat_activity
  WHERE datname = current_database() AND usename = current_user
    AND pid <> pg_backend_pid()
    AND (xact_start IS NOT NULL OR wait_event_type = 'Lock')
  ORDER BY (wait_event_type = 'Lock') DESC NULLS LAST, xact_start ASC
  LIMIT 51
  """

  def repos do
    if Code.ensure_loaded?(Ecto.Repo) and Process.whereis(Ecto.Repo.Registry) do
      for name <- apply(Ecto.Repo, :all_running, []),
          meta = lookup(name),
          do: {inspect(name), meta}
    else
      []
    end
  rescue
    # The registry may disappear between discovery and inspection during shutdown.
    ArgumentError -> []
  end

  defp lookup(name) do
    case apply(Ecto.Adapter, :lookup_meta, [name]) do
      %{adapter: Ecto.Adapters.Postgres, pid: _, opts: opts} = meta when is_list(opts) -> meta
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp discover do
    ecto = repos()
    {extra, partial} = Discovery.standalone(ecto)
    {ecto ++ extra, partial}
  end

  def local do
    {targets, partial} = discover()
    Map.put(pools(targets), :discovery_partial, partial)
  end

  def report(repo, server) do
    {targets, partial} = discover()
    matches = Enum.filter(targets, fn {name, _} -> is_nil(repo) or name == repo end)

    cond do
      matches == [] ->
        {:error, "No matching running PostgreSQL pool"}

      server and (length(matches) != 1 or (is_nil(repo) and partial)) ->
        {:error, "Select one repo or standalone pool for server diagnostics"}

      true ->
        result = Map.put(pools(matches), :discovery_partial, partial)
        tables = :ets.all()
        entries = Owners.collect(result.pools, tables)
        rows = result.pools |> Owners.attach(entries) |> Callers.attach(tables)
        result = %{result | pools: rows}

        if server do
          [{_, meta}] = matches
          {:ok, Map.put(result, :server, Owners.correlate(activity(meta), entries))}
        else
          {:ok, result}
        end
    end
  end

  def pools([]), do: %{pools: [], omitted: 0}

  def pools(repos) do
    targets =
      for {name, meta} <- repos, {partition, pool} <- partitions(meta) do
        {%{
           name: name,
           source: Map.get(meta, :source, :ecto),
           partition: partition,
           pool_size: meta.opts[:pool_size]
         }, pool, meta.opts[:pool]}
      end

    # DBConnection's metrics call can wait indefinitely. Limit both fan-out and time.
    selected = Enum.take(targets, @max_pools)

    results =
      Task.async_stream(selected, &metrics/1,
        max_concurrency: @max_pools,
        timeout: 150,
        on_timeout: :kill_task
      )

    rows =
      for {{base, _, _}, result} <- Enum.zip(selected, results) do
        case result do
          {:ok, metrics} when is_map(metrics) -> Map.merge(base, metrics)
          _ -> Map.put(base, :status, :unavailable)
        end
      end

    %{pools: rows, omitted: length(targets) - length(rows)}
  end

  defp partitions(%{partition_supervisor: {name, count}}) do
    for i <- 0..(count - 1), do: {i, {:via, PartitionSupervisor, {name, i}}}
  end

  defp partitions(%{pid: pid}), do: [{0, pid}]

  defp metrics({_, pool, mod}) do
    metrics =
      apply(DBConnection, :get_connection_metrics, [
        pool,
        [pool: mod || DBConnection.ConnectionPool]
      ])

    # Ownership proxies are checkouts, not extra pool capacity.
    Enum.find_value(metrics, fn
      %{source: {:pool, pid}, ready_conn_count: ready, checkout_queue_length: waiting} ->
        status =
          cond do
            waiting > 0 -> :queued
            ready == 0 -> :no_ready_connections
            true -> :ok
          end

        %{pid: inspect(pid), ready: ready, waiting: waiting, status: status}

      _ ->
        nil
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def findings(rows) do
    for %{status: :queued} = pool <- rows do
      Diagnostics.finding(
        :pool_queue,
        pool.waiting >= 10,
        pool,
        "Check PostgreSQL lock waits and long transactions. Repeat to confirm checkout pressure.",
        pool.waiting
      )
    end
  end

  defp activity(meta) do
    opts = [queue: false, timeout: 1000, log: false, telemetry_event: nil]

    result =
      case meta do
        %{source: :standalone, pid: pid} ->
          apply(Postgrex, :query, [pid, @query, [], [queue: false, timeout: 1000]])

        _ ->
          apply(Ecto.Adapters.SQL, :query, [meta, @query, [], opts])
      end

    case result do
      {:ok, %{rows: rows}} -> summarize(rows)
      _ -> %{status: :unavailable}
    end
  rescue
    _ -> %{status: :unavailable}
  catch
    :exit, _ -> %{status: :unavailable}
  end

  def summarize(rows) do
    transactions =
      for [pid, state, wait, age, state_age, blockers] <- Enum.take(rows, 50) do
        flags =
          for {flag, true} <- [
                lock_wait: wait == "Lock",
                long_transaction: is_integer(age) and age >= 30_000,
                idle_in_transaction:
                  state in ["idle in transaction", "idle in transaction (aborted)"]
              ],
              do: flag

        %{
          backend_pid: pid,
          state: state,
          wait_type: wait,
          transaction_ms: age,
          state_ms: state_age,
          blocking_pids: blockers,
          flags: flags
        }
      end

    %{
      status: :ok,
      scope: :database_and_role,
      truncated: length(rows) > 50,
      transactions: transactions
    }
  end
end
