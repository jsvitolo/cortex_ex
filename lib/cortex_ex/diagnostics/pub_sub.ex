defmodule CortexEx.Diagnostics.PubSub do
  @moduledoc false
  alias CortexEx.PubSub

  @max_servers 16
  @max_entries 10_000
  @subscriptions [
    {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}, {:is_pid, :"$2"}], [{{:"$1", :"$2"}}]}
  ]

  def servers(filter) do
    Process.registered()
    |> Enum.filter(fn name ->
      (is_nil(filter) or filter in [label(name), Atom.to_string(name)]) and
        :ets.whereis(name) != :undefined and pubsub?(name)
    end)
    |> Enum.sort()
  end

  defp pubsub?(name) do
    match?({:ok, {adapter, _}} when is_atom(adapter), Registry.meta(name, :pubsub))
  rescue
    ArgumentError -> false
  end

  def label(name), do: String.replace_prefix(Atom.to_string(name), "Elixir.", "")
  def entries(name), do: Registry.select(name, @subscriptions)

  def run(args) when is_map(args) do
    seconds = Map.get(args, "window_seconds", 60)
    interval = Map.get(args, "sample_ms", 250)
    limit = Map.get(args, "limit", 20)
    name = args["pubsub"]

    with true <- Map.keys(args) -- ~w(pubsub window_seconds sample_ms limit) == [],
         true <- seconds in 1..3600 and interval in 50..1000 and limit in 1..50,
         true <-
           not Map.has_key?(args, "pubsub") or (is_binary(name) and byte_size(name) in 1..256),
         servers <- servers(name),
         true <- is_nil(name) or servers != [] do
      report(servers, seconds, interval, limit) |> Jason.encode()
    else
      _ -> {:error, "Invalid PubSub options or unknown local server"}
    end
  rescue
    ArgumentError -> {:error, "PubSub observations unavailable"}
  end

  def run(_), do: {:error, "Expected an object"}

  defp report(servers, seconds, interval, limit) do
    selected = Enum.take(servers, @max_servers)
    {table, key} = PubSub.context()
    {first, skipped, _} = scan(selected, key)
    before = mailboxes(first)
    start = System.monotonic_time(:millisecond)
    if map_size(before) > 0, do: Process.sleep(interval)
    {last, missed, excluded} = scan(selected, key)
    current = mailboxes(last)
    elapsed = System.monotonic_time(:millisecond) - start
    {counts, capped} = PubSub.observations(table, seconds)
    memberships = Enum.frequencies_by(last, &elem(&1, 2))
    initial = MapSet.new(first)

    # An observed topic can lose its final subscriber during the window.
    observed =
      for {{server, id}, _} <- counts,
          server in selected,
          label(server) not in missed,
          into: %{},
          do: {{server, id}, []}

    grouped = Map.merge(observed, Enum.group_by(last, &{elem(&1, 0), elem(&1, 1)}))

    rows =
      for {{server, id}, subscriptions} <- grouped do
        subscribers =
          for {_, _, pid} = entry <- subscriptions,
              MapSet.member?(initial, entry),
              is_integer(before[pid]),
              is_integer(current[pid]) do
            delta = current[pid] - before[pid]

            %{
              pid: inspect(pid),
              mailbox: current[pid],
              delta: delta,
              shared: memberships[pid] > 1,
              pressure: (before[pid] >= 100 and current[pid] >= 100) or delta >= 10
            }
          end

        slow = Enum.filter(subscribers, & &1.pressure)
        volume = counts[{server, id}]

        %{
          pubsub: label(server),
          topic_id: id,
          subscriber_count: length(subscriptions),
          compared: length(subscribers),
          suspected_slow: length(slow),
          slow_subscribers: slow |> Enum.sort_by(& &1.mailbox, :desc) |> Enum.take(5),
          max_mailbox: subscribers |> Enum.map(& &1.mailbox) |> Enum.max(fn -> nil end),
          observed_broadcasts: volume,
          estimated_local_recipients:
            if(volume && subscriptions != [], do: volume * length(subscriptions))
        }
      end

    ranked =
      Enum.sort_by(
        rows,
        &{&1.suspected_slow, &1.estimated_local_recipients || 0, &1.subscriber_count,
         &1.observed_broadcasts || 0},
        :desc
      )

    %{
      sample_ms: elapsed,
      window_seconds: seconds,
      topics: Enum.take(ranked, limit),
      coverage: %{
        matched_servers: length(servers),
        omitted_servers: length(servers) - length(selected),
        skipped_servers: Enum.uniq(skipped ++ missed),
        omitted_topics: max(0, length(rows) - limit),
        broadcast_buffer_capped: capped,
        excluded_long_subscriptions: excluded,
        subscriptions: length(last)
      }
    }
  end

  defp mailboxes(entries) do
    for pid <- Enum.uniq(Enum.map(entries, &elem(&1, 2))),
        {:message_queue_len, n} <- [Process.info(pid, :message_queue_len)],
        into: %{},
        do: {pid, n}
  end

  # Registry.select has no pagination. Skip oversized registries before
  # projecting topic/PID pairs. Never fetch subscriber metadata.
  defp scan(servers, key) do
    Enum.reduce(servers, {[], [], 0}, fn server, {acc, skipped, excluded} ->
      case read(server, @max_entries - length(acc) - excluded, key) do
        nil -> {acc, [label(server) | skipped], excluded}
        {pairs, dropped} -> {pairs ++ acc, skipped, excluded + dropped}
      end
    end)
  end

  defp read(server, remaining, key) do
    if Registry.count(server) <= remaining do
      pairs = entries(server)

      if length(pairs) <= remaining do
        Enum.reduce(Enum.uniq(pairs), {[], 0}, fn {topic, pid}, {rows, dropped} ->
          case PubSub.topic_id(server, topic, key) do
            nil -> {rows, dropped + 1}
            id -> {[{server, id, pid} | rows], dropped}
          end
        end)
      end
    end
  rescue
    ArgumentError -> nil
  end
end
