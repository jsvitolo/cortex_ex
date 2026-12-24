defmodule CortexEx.PubSub do
  @moduledoc """
  Optional local broadcast observations for `pubsub_diagnose`.
  Call `note_broadcast/2` once after a successful broadcast. No payload is needed.
  """
  @capacity 2048
  @max_topic_bytes 1024

  @doc false
  def init do
    # Owned by the telemetry tracker. A fixed ring avoids sending a cast for
    # every broadcast or creating unbounded per-topic counters.
    table = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])
    :persistent_term.put(__MODULE__, {table, :crypto.strong_rand_bytes(32)})
  end

  @doc false
  def clear do
    {table, _} = :persistent_term.get(__MODULE__)
    :ets.delete_all_objects(table)
  end

  @doc "Count one observed broadcast on this node without inspecting the message."
  def note_broadcast(server, topic) when is_atom(server) and is_binary(topic) do
    {table, key} = :persistent_term.get(__MODULE__)

    if id = topic_id(server, topic, key) do
      slot = :ets.update_counter(table, :cursor, {2, 1, @capacity - 1, 0}, {:cursor, -1})
      :ets.insert(table, {slot, System.monotonic_time(:millisecond), server, id})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def topic_id(server, topic, key) when byte_size(topic) <= @max_topic_bytes do
    :crypto.mac(:hmac, :sha256, key, [Atom.to_string(server), 0, topic])
    |> binary_part(0, 12)
    |> Base.encode16(case: :lower)
  end

  def topic_id(_, _, _), do: nil

  @doc false
  def context, do: :persistent_term.get(__MODULE__)

  @doc false
  def observations(table, seconds) do
    cutoff = System.monotonic_time(:millisecond) - seconds * 1000
    rows = for {_, at, server, id} <- :ets.tab2list(table), at >= cutoff, do: {server, id}
    {Enum.frequencies(rows), length(rows) == @capacity}
  end
end
