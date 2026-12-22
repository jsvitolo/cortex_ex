defmodule CortexEx.Diagnostics.Ets do
  @moduledoc false
  # Table metadata only (name, owner, size, memory); never the contents.

  alias CortexEx.Diagnostics

  @mib 1024 * 1024

  def collect do
    word = :erlang.system_info(:wordsize)

    for table <- :ets.all(), info = :ets.info(table), is_list(info), into: %{} do
      {table,
       %{
         id: info[:id],
         name: info[:name],
         owner: info[:owner],
         type: info[:type],
         size: info[:size],
         memory_bytes: info[:memory] * word
       }}
    end
  end

  def findings(now, before) do
    for {table, info} <- now, info.memory_bytes >= 100 * @mib do
      evidence = %{
        table: inspect(info.name),
        type: info.type,
        pid: inspect(info.owner),
        owner_name:
          case Process.info(info.owner, :registered_name) do
            {:registered_name, name} when is_atom(name) and name != [] -> inspect(name)
            _ -> nil
          end,
        size: info.size,
        memory_bytes: info.memory_bytes
      }

      evidence =
        case before && before[table] do
          %{size: size} -> Map.put(evidence, :size_delta, info.size - size)
          _ -> evidence
        end

      Diagnostics.finding(
        :large_ets_table,
        info.memory_bytes >= 500 * @mib,
        evidence,
        "Check whether entries are ever deleted, and compare size across repeated calls. ets_tables lists every table.",
        info.memory_bytes / (100 * @mib)
      )
    end
  end
end
