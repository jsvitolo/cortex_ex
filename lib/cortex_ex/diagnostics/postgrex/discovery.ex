defmodule CortexEx.Diagnostics.Postgrex.Discovery do
  @moduledoc false

  @root DBConnection.ConnectionPool.Supervisor
  @max_groups 128

  # Read child identifiers only. Pool state and start arguments can contain
  # credentials. The same tree includes Ecto and non-PostgreSQL pools.
  def standalone(repos) do
    if Process.whereis(@root) && Code.ensure_loaded?(Postgrex) do
      excluded = MapSet.new(repos, fn {_, meta} -> meta.pid end)

      groups =
        for {_, pid, :supervisor, [DBConnection.ConnectionPool.Pool]} <- children(@root),
            is_pid(pid),
            do: pid

      results =
        groups
        |> Enum.take(@max_groups)
        |> Task.async_stream(&pool(&1, excluded),
          max_concurrency: 32,
          timeout: 75,
          on_timeout: :kill_task
        )
        |> Enum.to_list()

      pools = for {:ok, {_, _} = entry} <- results, do: entry

      partial =
        length(groups) > @max_groups or
          Enum.any?(results, &(&1 == {:ok, :unknown} or match?({:exit, _}, &1)))

      {Enum.uniq_by(pools, fn {_, meta} -> meta.pid end), partial}
    else
      {[], false}
    end
  catch
    :exit, _ -> {[], true}
  end

  defp children(pid), do: GenServer.call(pid, :which_children, 50)

  defp pool(group, excluded) do
    case children(group) do
      [{{Postgrex.Protocol, pid, _}, _, :worker, _} | _] = workers when is_pid(pid) ->
        if not MapSet.member?(excluded, pid) and not managed?(pid, excluded) and
             Enum.all?(workers, &match?({{Postgrex.Protocol, ^pid, _}, _, :worker, _}, &1)) and
             apply(DBConnection, :connection_module, [pid]) == {:ok, Postgrex.Protocol} do
          {"postgrex:" <> inspect(pid),
           %{pid: pid, source: :standalone, opts: [pool_size: length(workers)]}}
        end

      _ ->
        nil
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  # PartitionSupervisor and SQL sandbox managers own an inner pool. Never
  # expose it as a separate query target which would bypass its manager.
  defp managed?(pid, excluded) do
    with [parent | _] <- dictionary(pid, :"$ancestors"),
         owner when is_pid(owner) <- GenServer.whereis(parent) do
      MapSet.member?(excluded, owner) or
        match?({DBConnection.Ownership.Manager, _, _}, dictionary(owner, :"$initial_call"))
    else
      _ -> false
    end
  end

  defp dictionary(pid, key) do
    case Process.info(pid, {:dictionary, key}) do
      {_, value} -> value
      _ -> nil
    end
  rescue
    ArgumentError ->
      with {:dictionary, items} <- Process.info(pid, :dictionary), do: Keyword.get(items, key)
  end
end
