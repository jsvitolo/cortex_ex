defmodule CortexEx.BroadwayTracker do
  @moduledoc false
  use GenServer
  @compile {:no_warn_undefined, [Broadway, :telemetry]}
  @max_pipelines 20
  @events [
    [:broadway, :topology, :init],
    [:broadway, :processor, :message, :stop],
    [:broadway, :processor, :message, :exception],
    [:broadway, :processor, :stop],
    [:broadway, :batch_processor, :stop]
  ]
  @samples 128

  def start_link(_) do
    if Code.ensure_loaded?(Broadway) and function_exported?(Broadway, :all_running, 0) and
         function_exported?(Broadway, :topology, 1) and Code.ensure_loaded?(:telemetry) and
         Process.whereis(:telemetry_handler_table) != nil do
      GenServer.start_link(__MODULE__, [], name: __MODULE__)
    else
      :ignore
    end
  end

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    :ets.insert(__MODULE__, {:partial, true})
    :telemetry.detach(__MODULE__)
    :ok = :telemetry.attach_many(__MODULE__, @events, &__MODULE__.event/4, nil)
    send(self(), :discover)
    {:ok, nil}
  end

  @impl true
  def terminate(_, _), do: :telemetry.detach(__MODULE__)

  # Keep discovery (which may scan persistent_term) off the recorder and MCP paths.
  @impl true
  def handle_info(:discover, state) do
    Process.send_after(self(), :discover, 30_000)
    cutoff = System.monotonic_time(:second) - 60

    for {_, _, table, _} <- :ets.tab2list(__MODULE__) do
      :ets.select_delete(table, [
        {{{:count, :_, :_, :"$1"}, :_, :_, :_}, [{:<, :"$1", cutoff}], [true]}
      ])
    end

    :ets.insert(__MODULE__, {:partial, true})
    names = Broadway.all_running()
    Enum.each(names, &register/1)

    :ets.insert(
      __MODULE__,
      {:partial, length(names) > @max_pipelines or Enum.any?(names, &(not is_atom(&1)))}
    )

    {:noreply, state}
  rescue
    _ -> {:noreply, state}
  catch
    :exit, _ -> {:noreply, state}
  end

  def handle_info({:pipeline, name}, state) do
    register(name)
    {:noreply, state}
  end

  def handle_info({:DOWN, _, :process, pid, _}, state) do
    for {key, ^pid, table, _} <- :ets.tab2list(__MODULE__) do
      :ets.delete(__MODULE__, key)
      :ets.delete(table)
    end

    {:noreply, state}
  end

  defp register(name) when is_atom(name) and not is_nil(name) do
    with pid when is_pid(pid) <- Process.whereis(name) do
      case :ets.lookup(__MODULE__, {:pipeline, name}) do
        [{_, ^pid, _, _}] ->
          :ok

        [{_, _, old, _}] ->
          :ets.delete(old)
          open(name, pid)

        [] ->
          if :ets.info(__MODULE__, :size) < @max_pipelines + 1 do
            open(name, pid)
          else
            :ets.insert(__MODULE__, {:partial, true})
          end
      end
    end
  end

  defp register(_), do: :ets.insert(__MODULE__, {:partial, true})

  defp open(name, pid) do
    Process.monitor(pid)
    table = :ets.new(__MODULE__, [:public, write_concurrency: true])
    :ets.insert(__MODULE__, {{:pipeline, name}, pid, table, System.monotonic_time(:millisecond)})
  end

  # Runs in the Broadway process. Never forward a message, producer configuration,
  # exception or callback context to another process or store it in ETS.
  def event([:broadway, :topology, :init], _, %{config: config}, _) do
    name = config[:name]
    if pid = Process.whereis(__MODULE__), do: send(pid, {:pipeline, if(is_atom(name), do: name)})
  rescue
    _ -> :ok
  end

  def event(event, %{duration: duration}, %{topology_name: name} = meta, _)
      when is_integer(duration) and is_atom(name) do
    case :ets.lookup(__MODULE__, {:pipeline, name}) do
      [{_, _, table, _}] -> update(table, event, meta, duration)
      _ -> :ok
    end
  rescue
    # A pipeline can stop while its last telemetry callback is running.
    _ -> :ok
  end

  def event(_, _, _, _), do: :ok

  defp update(table, [:broadway, :processor, :message, _], %{processor_key: key}, duration)
       when is_atom(key),
       do: latency(table, :processor, key, duration)

  defp update(table, [:broadway, :processor, :stop], %{processor_key: key} = m, _)
       when is_atom(key) do
    count(
      table,
      :processor,
      key,
      length(m.successful_messages_to_ack),
      length(m.failed_messages),
      length(m.successful_messages_to_forward)
    )
  end

  defp update(
         table,
         [:broadway, :batch_processor, :stop],
         %{batch_info: %{batcher: key}} = m,
         duration
       )
       when is_atom(key) do
    count(
      table,
      :batch_processor,
      key,
      length(m.successful_messages),
      length(m.failed_messages),
      0
    )

    latency(table, :batch_processor, key, duration)
  end

  defp count(table, stage, key, ok, failed, forwarded) do
    k = {:count, stage, key, System.monotonic_time(:second)}
    :ets.update_counter(table, k, [{2, ok}, {3, failed}, {4, forwarded}], {k, 0, 0, 0})
  end

  defp latency(table, stage, key, duration) do
    counter = {:index, stage, key}
    slot = :ets.update_counter(table, counter, {2, 1, @samples - 1, 0}, {counter, -1})

    :ets.insert(
      table,
      {{:time, stage, key, slot}, System.monotonic_time(:second),
       System.convert_time_unit(duration, :native, :microsecond)}
    )
  end

  def pipelines do
    entries = :ets.tab2list(__MODULE__)

    {Enum.member?(entries, {:partial, true}),
     for(
       {{:pipeline, name}, pid, table, start} <- entries,
       Process.alive?(pid),
       do: {name, table, start}
     )}
  end

  def metrics(table, start) do
    now = System.monotonic_time(:millisecond)
    cutoff = Integer.floor_div(now, 1000) - 59
    seconds = max(1, min(now - start, now - cutoff * 1000)) / 1000
    rows = :ets.tab2list(table)

    counts =
      for {{:count, stage, key, at}, ok, failed, forwarded} <- rows,
          at >= cutoff,
          do: {{stage, key}, ok, failed, forwarded}

    times = for {{:time, stage, key, _}, at, us} <- rows, at >= cutoff, do: {{stage, key}, us}
    by_stage = Enum.group_by(counts, &elem(&1, 0))
    durations = Enum.group_by(times, &elem(&1, 0), &elem(&1, 1))
    groups = Enum.uniq(Map.keys(by_stage) ++ Map.keys(durations))

    stages =
      for {stage, key} = group <- Enum.sort(groups) do
        {ok, failed, forwarded} =
          Enum.reduce(Map.get(by_stage, group, []), {0, 0, 0}, fn
            {_, a, b, c}, {x, y, z} -> {x + a, y + b, z + c}
          end)

        sorted = Enum.sort(Map.get(durations, group, []))

        %{
          stage: stage,
          key: key,
          successful: ok,
          failed: failed,
          forwarded: forwarded,
          messages_per_second: Float.round((ok + failed + forwarded) / seconds, 2),
          latency_samples: length(sorted),
          p50_ms: percentile(sorted, 50),
          p95_ms: percentile(sorted, 95),
          p99_ms: percentile(sorted, 99)
        }
      end

    ok = Enum.sum(Enum.map(stages, & &1.successful))
    failed = Enum.sum(Enum.map(stages, & &1.failed))

    %{
      window_seconds: seconds,
      successful: ok,
      failed: failed,
      messages_per_second: Float.round((ok + failed) / seconds, 2),
      stages: stages
    }
  end

  defp percentile([], _), do: nil
  defp percentile(sorted, p), do: Enum.at(sorted, ceil(length(sorted) * p / 100) - 1) / 1000
end
