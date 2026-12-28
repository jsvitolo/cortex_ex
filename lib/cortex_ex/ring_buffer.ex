defmodule CortexEx.RingBuffer do
  @moduledoc false
  # Bounded history, newest first, owned by the process that calls new/2.
  #
  # Entries live in a compressed private table instead of the owner's heap.
  # Trimming a list on every event copies the whole history each time, and a
  # large live heap is retained at up to twice its size between collections.

  @enforce_keys [:table, :max_size]
  defstruct [:table, :max_size, next: 0]

  def new(name, max_size) when is_atom(name) and is_integer(max_size) and max_size > 0 do
    %__MODULE__{table: :ets.new(name, [:ordered_set, :private, :compressed]), max_size: max_size}
  end

  # Keys decrease, so the table order is newest to oldest.
  def push(%__MODULE__{table: table, next: next, max_size: max} = buffer, entry) do
    :ets.insert(table, {-next, entry})
    :ets.delete(table, max - next)
    %{buffer | next: next + 1}
  end

  def to_list(%__MODULE__{table: table}), do: :ets.select(table, [{{:_, :"$1"}, [], [:"$1"]}])

  def take(%__MODULE__{} = buffer, count), do: buffer |> stream() |> Enum.take(count)

  # Reads entries one at a time, without loading the full history.
  def stream(%__MODULE__{table: table}) do
    Stream.unfold(:ets.first(table), fn
      :"$end_of_table" -> nil
      key -> {:ets.lookup_element(table, key, 2), :ets.next(table, key)}
    end)
  end

  def clear(%__MODULE__{table: table} = buffer) do
    :ets.delete_all_objects(table)
    buffer
  end

  # A small slice of a request body keeps the whole body alive while retained.
  def detach(binary) when is_binary(binary) do
    if :binary.referenced_byte_size(binary) > byte_size(binary),
      do: :binary.copy(binary),
      else: binary
  end
end
