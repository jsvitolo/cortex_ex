defmodule CortexEx.Diagnostics.Postgrex.Callers do
  @moduledoc false

  @limit 50
  @infrastructure [:kernel, :stdlib, :elixir, :db_connection, :postgrex, :ecto, :ecto_sql]
  # DBConnection.ConnectionPool.Queue also stores ready connections, using
  # two-element keys. Only inspect the three-element checkout keys.
  @requests [
    {{{:"$1", :_, {:"$2", :"$3"}}},
     [{:is_integer, :"$1"}, {:is_pid, :"$2"}, {:is_reference, :"$3"}], [:"$_"]}
  ]

  def attach(rows, tables) do
    queues =
      for table <- tables,
          :ets.info(table, :name) == DBConnection.ConnectionPool.Queue,
          pid = :ets.info(table, :owner),
          is_pid(pid),
          into: %{},
          do: {inspect(pid), table}

    for row <- rows do
      waiters =
        case row do
          %{waiting: 0} -> []
          %{pid: pid} -> waiting(queues[pid])
          _ -> nil
        end

      Map.merge(row, %{
        waiters: waiters,
        waiters_complete: is_list(waiters) and length(waiters) == row.waiting
      })
    end
  end

  defp waiting(nil), do: nil

  defp waiting(table) do
    case :ets.select(table, @requests, @limit) do
      :"$end_of_table" ->
        []

      {entries, _} ->
        for {{start, _, {pid, _}} = key} <- entries,
            Process.alive?(pid),
            location <- [location(pid)],
            :ets.member(table, key) do
          %{
            pid: inspect(pid),
            waiting_ms: max(0, System.monotonic_time(:millisecond) - start),
            location: location
          }
        end
    end
  rescue
    ArgumentError -> nil
  end

  def location(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} ->
        Enum.find_value(frames, fn {mod, _, _, _} = frame ->
          if Application.get_application(mod) not in @infrastructure, do: describe(frame)
        end) || Enum.find_value(frames, &describe/1)

      nil ->
        nil
    end
  end

  defp describe({mod, fun, arity, meta}) when is_integer(arity) do
    with file when not is_nil(file) <- meta[:file],
         line when is_integer(line) <- meta[:line] do
      %{
        module: inspect(mod),
        function: Atom.to_string(fun),
        arity: arity,
        file: Path.basename(to_string(file)),
        line: line
      }
    else
      _ -> nil
    end
  end

  defp describe(_), do: nil
end
