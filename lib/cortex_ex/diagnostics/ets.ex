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

  # Resolve once to a table identifier. A replacement with the same registered
  # name must not become the target of an in-flight scan.
  def resolve(name) do
    id =
      case name do
        "#Reference<" <> rest -> :erlang.list_to_ref(String.to_charlist("#Ref<" <> rest))
        _ -> :ets.whereis(String.to_existing_atom(name))
      end

    with true <- is_reference(id),
         info when is_list(info) <- :ets.info(id) do
      {:ok, id, metadata(info)}
    else
      _ -> {:error, "ETS table not found"}
    end
  rescue
    ArgumentError -> {:error, "ETS table not found"}
  end

  def metadata(info) do
    bytes = info[:memory] * :erlang.system_info(:wordsize)

    %{
      id: inspect(info[:id]),
      name: Atom.to_string(info[:name]),
      named_table: info[:named_table],
      type: info[:type],
      protection: info[:protection],
      keypos: info[:keypos],
      owner: inspect(info[:owner]),
      heir: if(is_pid(info[:heir]), do: inspect(info[:heir])),
      compressed: info[:compressed],
      size: info[:size],
      memory_bytes: bytes,
      allocated_bytes_per_object: if(info[:size] > 0, do: Float.round(bytes / info[:size], 2))
    }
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
        "Check whether entries are ever deleted, and compare size across repeated calls. Use ets_table for metadata or ets_analysis for a bounded sample with data access.",
        info.memory_bytes / (100 * @mib)
      )
    end
  end
end
