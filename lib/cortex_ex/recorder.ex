defmodule CortexEx.Recorder do
  @moduledoc false
  use GenServer

  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.{Memory, VMConfig}
  alias CortexEx.Prometheus
  alias CortexEx.Recorder.Trends

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  # Keep only aggregate counts from explicit inspections, never stacks or PIDs.
  def note_hot_spots(statuses) do
    counts = Map.take(statuses, [:active, :waiting, :gc, :exited, :other])
    GenServer.cast(__MODULE__, {:hot_spots, Map.put(counts, :windows, 1)})
  end

  def note_handler_watch(failures) do
    GenServer.cast(
      __MODULE__,
      {:handler_watch, Map.put(Map.take(failures, [:error, :throw, :exit]), :windows, 1)}
    )
  end

  @impl true
  def handle_cast({kind, _}, %{timer: nil} = state) when kind in [:hot_spots, :handler_watch],
    do: {:noreply, state}

  def handle_cast({kind, counts}, state) when kind in [:hot_spots, :handler_watch] do
    totals = Map.merge(state[kind], counts, fn _, a, b -> a + b end)
    {:noreply, Map.put(state, kind, totals)}
  end

  def attach_trend(report) do
    case GenServer.call(__MODULE__, :trend, 100) do
      nil -> report
      trend -> Map.put(report, :history, trend)
    end
  catch
    :exit, _ -> report
  end

  @impl true
  def init(opts) do
    config =
      Keyword.get_lazy(opts, :config, fn ->
        Application.get_env(:cortex_ex, :flight_recorder, [])
      end)

    enabled = Keyword.get(config, :enabled, Application.get_env(:cortex_ex, :recorder, false))
    interval = Keyword.get(config, :interval_ms, 10_000)
    minutes = Keyword.get(config, :retention_minutes, 60)
    top = Keyword.get(config, :top_processes, 20)
    tables = Keyword.get(config, :top_tables, 10)

    unless tables in 1..50 and is_boolean(enabled) and interval in 1_000..60_000 and
             minutes in 1..1440 and
             top in 1..50 do
      raise ArgumentError, "invalid flight_recorder configuration"
    end

    state = %{
      prometheus: Prometheus.init_cache(),
      # Up to 3600 samples with repeated keys and labels, read a few at a time.
      table: :ets.new(__MODULE__, [:ordered_set, :private, :compressed]),
      interval: interval,
      retention: minutes * 60_000,
      top: top,
      tables: tables,
      previous: %{},
      pool_backends: %{},
      oban_progress: %{},
      gc: nil,
      config_snapshot: nil,
      handler_watch: %{},
      hot_spots: %{},
      consecutive: 0,
      capacity: min(3600, div(minutes * 60_000, interval) + 1),
      timer: nil,
      waiters: %{},
      cost_ms: 0,
      next_interval: interval
    }

    {:ok, if(enabled, do: schedule(state, 0), else: state)}
  end

  defp schedule(state, delay) do
    %{state | timer: :erlang.start_timer(delay, self(), :sample)}
  end

  @impl true
  def handle_info({:timeout, ref, :sample}, %{timer: ref} = state) do
    state = capture(state)
    # Each scan leaves garbage behind. Release it while idle until the next one.
    {:noreply, schedule(state, state.next_interval), :hibernate}
  end

  def handle_info({:timeout, _, :sample}, state), do: {:noreply, state}

  def handle_info({:timeout, ref, :wait}, state) do
    case Map.pop(state.waiters, ref) do
      {nil, _} ->
        {:noreply, state}

      {{from, baseline}, rest} ->
        GenServer.reply(from, %{status: :timeout, baseline: baseline})
        {:noreply, %{state | waiters: rest}}
    end
  end

  @impl true
  def handle_call({:wait, timeout}, from, state) do
    prune(state)

    case latest(state) do
      %{alerts: baseline} when not is_nil(state.timer) and map_size(state.waiters) < 100 ->
        ref = :erlang.start_timer(timeout, self(), :wait)
        {:noreply, %{state | waiters: Map.put(state.waiters, ref, {from, baseline})}}

      _ when is_nil(state.timer) ->
        {:reply, {:error, "Start record before waiting for problems"}, state}

      _ ->
        {:reply, {:error, "Recorder busy, try again shortly"}, state}
    end
  end

  def handle_call(action, _, state) do
    prune(state)
    {reply, state} = request(action, state)
    {:reply, reply, state}
  end

  # Repeated start/stop or manual snapshots cannot bypass the sampling budget.
  defp refresh(state) do
    case :ets.last(state.table) do
      :"$end_of_table" ->
        capture(state)

      id ->
        age = System.monotonic_time(:millisecond) - :ets.lookup_element(state.table, id, 2)
        if age >= state.next_interval, do: capture(state), else: state
    end
  end

  defp request(:capture, state) do
    state = if state.timer, do: state, else: refresh(state)
    request({:snapshot, nil, nil}, state)
  end

  defp request(:start, %{timer: nil} = state) do
    state = refresh(state)

    # Starting may reuse a recent manual capture. Preserve its original age.
    if state.prometheus do
      for {_, start, sample} <- :ets.lookup(state.table, :ets.last(state.table)) do
        Prometheus.publish(state.prometheus, sample, start, state.next_interval)
      end
    end

    request(:status, schedule(state, state.next_interval))
  end

  defp request(:start, state), do: request(:status, state)

  defp request(:stop, state) do
    Prometheus.clear(state.prometheus)
    if state.timer, do: :erlang.cancel_timer(state.timer)

    for {ref, {from, _}} <- state.waiters do
      :erlang.cancel_timer(ref)
      GenServer.reply(from, %{status: :stopped})
    end

    request(:status, %{
      state
      | timer: nil,
        waiters: %{},
        previous: %{},
        oban_progress: %{},
        consecutive: 0,
        handler_watch: %{},
        hot_spots: %{}
    })
  end

  defp request(:status, state) do
    {%{
       running: state.timer != nil,
       samples: :ets.info(state.table, :size),
       capacity: state.capacity,
       interval_ms: state.interval,
       next_interval_ms: state.next_interval,
       last_collection_ms: state.cost_ms,
       retention_minutes: div(state.retention, 60_000)
     }, state}
  end

  defp request(:oban_progress, state) do
    progress = if state.timer && latest(state), do: state.oban_progress, else: %{}
    {progress, state}
  end

  defp request(:heap_growth, state) do
    last = latest(state)
    trends = if last, do: Enum.filter(last.trends, &(&1.type == :heap_growth)), else: []

    result = %{
      running: state.timer != nil,
      sample_id: last && last.id,
      at: last && last.at,
      window: Trends.window(),
      consecutive_samples: if(last, do: last.heap_window, else: 0),
      top_heaps: if(last, do: last.top_heaps, else: []),
      trends: trends
    }

    {result, state}
  end

  defp request(:trend, state) do
    first = lookup(state, :ets.first(state.table))
    last = latest(state)
    trend = if first && first.id != last.id, do: diff(first, last)
    {trend, state}
  end

  defp request(:cluster_history, state) do
    samples =
      for sample <- recent(state, :ets.last(state.table), 4, []) do
        %{
          at: sample.at,
          metrics:
            Map.take(sample.metrics, [
              :memory_bytes,
              :processes,
              :run_queue,
              :max_mailbox,
              :http_p95_ms
            ]),
          alerts: sample.alerts
        }
      end

    delta = if length(samples) >= 2, do: metric_delta(hd(samples), List.last(samples))
    {%{running: state.timer != nil, samples: samples, delta: delta}, state}
  end

  defp request({:history, limit}, state) do
    samples = recent(state, :ets.last(state.table), limit, [])
    trend = if length(samples) > 1, do: diff(hd(samples), List.last(samples))
    summaries = Enum.map(samples, &Map.drop(&1, [:top_processes]))
    {%{running: state.timer != nil, samples: summaries, trend: trend}, state}
  end

  defp request({:snapshot, id, from}, state) do
    sample = if id, do: lookup(state, id), else: latest(state)
    baseline = if from, do: lookup(state, from)

    cond do
      is_nil(sample) or (from != nil and is_nil(baseline)) ->
        {{:error, "Sample unavailable or expired. Start record first."}, state}

      baseline && baseline.id > sample.id ->
        {{:error, "from_id must not be newer than id"}, state}

      true ->
        {%{sample: sample, trend: if(baseline, do: diff(baseline, sample))}, state}
    end
  end

  defp recent(_, :"$end_of_table", _, acc), do: acc
  defp recent(_, _, 0, acc), do: acc

  defp recent(state, id, n, acc) do
    sample = lookup(state, id)
    recent(state, :ets.prev(state.table, id), n - 1, [sample | acc])
  end

  defp latest(state), do: lookup(state, :ets.last(state.table))

  defp lookup(state, id) do
    case :ets.lookup(state.table, id) do
      [{_, _, sample}] -> sample
      [] -> nil
    end
  end

  defp prune(state) do
    table = state.table
    first = :ets.first(table)

    if first != :"$end_of_table" and
         (:ets.info(table, :size) > state.capacity or
            System.monotonic_time(:millisecond) - :ets.lookup_element(table, first, 2) >
              state.retention) do
      :ets.delete(table, first)
      prune(state)
    end
  end

  defp metric_delta(first, last) do
    for {key, value} <- last.metrics,
        is_number(value),
        old = first.metrics[key],
        is_number(old),
        into: %{},
        do: {key, value - old}
  end

  defp diff(first, last) do
    %{
      from_id: first.id,
      to_id: last.id,
      from: first.at,
      to: last.at,
      delta: metric_delta(first, last),
      ets_deltas: Trends.table_deltas(first, last),
      pool_deltas: Trends.pool_deltas(first, last),
      rabbitmq_deltas: CortexEx.Recorder.QueueHistory.deltas(first, last),
      hot_spots_delta: hot_spots_delta(first, last),
      trends: last.trends
    }
  end

  # Missing windows carry no evidence of a change in activity.
  defp hot_spots_delta(%{hot_spots: before}, %{hot_spots: current}) do
    Map.new(current, fn {key, value} -> {key, value - before[key]} end)
  end

  defp hot_spots_delta(_, _), do: nil

  defp capture(state) do
    start = System.monotonic_time(:millisecond)
    prune(state)
    recent = recent(state, :ets.last(state.table), state.consecutive, [])
    previous = if recent == [], do: %{}, else: state.previous
    baseline = if recent != [], do: state.config_snapshot
    {sample, counters, gc, config_snapshot} = collect(state, previous, baseline)

    {postgres, pool_backends} =
      CortexEx.Recorder.PoolHistory.track(
        sample.postgrex,
        if(recent == [], do: %{}, else: state.pool_backends)
      )

    {oban, oban_progress} =
      Diagnostics.ObanQueues.capture(if(recent == [], do: %{}, else: state.oban_progress))

    sample = Map.merge(sample, %{postgrex: postgres, oban: oban})
    pressure = Memory.gc_delta(if(recent != [], do: state.gc), gc)
    sample = Map.put(sample, :gc_pressure, pressure)
    sample = Map.put(sample, :heap_window, length(recent) + 1)

    sample =
      if state.hot_spots == %{}, do: sample, else: Map.put(sample, :hot_spots, state.hot_spots)

    sample =
      case state.handler_watch do
        %{windows: _} = counts ->
          sample = Map.put(sample, :handler_watch, counts)

          if Enum.any?([:error, :throw, :exit], &(Map.get(counts, &1, 0) > 0)),
            do: Map.update!(sample, :alerts, &[:telemetry_handler_failure | &1]),
            else: sample

        _ ->
          sample
      end

    trends = Trends.detect(recent ++ [sample])
    alerts = Enum.uniq(sample.alerts ++ Enum.map(trends, & &1.type))
    sample = Map.merge(sample, %{trends: trends, alerts: alerts})

    state = %{
      state
      | previous: counters,
        pool_backends: pool_backends,
        oban_progress: oban_progress,
        gc: gc,
        config_snapshot: config_snapshot,
        handler_watch: %{},
        hot_spots: %{},
        consecutive: min(length(recent) + 1, Trends.window() - 1)
    }

    CortexEx.Recorder.Archive.capture(sample, List.last(recent))
    :ets.insert(state.table, {sample.id, start, sample})
    prune(state)

    waiting =
      Map.reject(state.waiters, fn {ref, {from, baseline}} ->
        case sample.alerts -- baseline do
          [] ->
            false

          new ->
            :erlang.cancel_timer(ref)

            GenServer.reply(from, %{
              status: :problem,
              sample_id: sample.id,
              alerts: new,
              baseline: baseline
            })

            true
        end
      end)

    cost = System.monotonic_time(:millisecond) - start
    # Leave at least 100 times the observed collection duration before the next scan.
    interval = max(state.interval, cost * 100)
    if state.timer, do: Prometheus.publish(state.prometheus, sample, start, interval)
    %{state | waiters: waiting, cost_ms: cost, next_interval: interval}
  end

  defp collect(state, previous, baseline) do
    vm = Diagnostics.vm_metrics(Map.new(:erlang.memory()))
    config_snapshot = VMConfig.snapshot()
    config = VMConfig.report(baseline, config_snapshot, vm)
    native = Memory.native(vm.memory_bytes.total)
    gc = Memory.gc_snapshot()
    pids = Process.list() |> List.delete(self()) |> Diagnostics.sample_processes()

    counters =
      for pid <- pids,
          info = Process.info(pid, [:message_queue_len, :memory, :reductions, :total_heap_size]),
          into: %{} do
        {pid,
         %{
           queue: info[:message_queue_len],
           memory: info[:memory],
           heap_words: info[:total_heap_size],
           reductions: info[:reductions],
           at: System.monotonic_time(:millisecond)
         }}
      end

    processes =
      counters
      |> Enum.sort_by(fn {_, item} -> {item.queue, item.memory} end, :desc)
      |> Enum.take(state.top)
      |> Enum.map(fn {pid, info} ->
        %{pid: inspect(pid), message_queue_len: info.queue, memory_bytes: info.memory}
      end)

    reductions =
      Diagnostics.reductions(counters, previous)
      |> Enum.take(state.top)
      |> Enum.map(fn item ->
        %{
          pid: inspect(item.pid),
          reductions_delta: item.delta,
          reductions_per_second: item.reductions_per_second,
          share: item.share
        }
      end)

    tables =
      Diagnostics.Ets.collect()
      |> Enum.reject(fn {table, _} -> table == state.table end)
      |> Enum.sort_by(fn {_, info} -> info.memory_bytes end, :desc)
      |> Enum.take(state.tables)
      |> Enum.map(fn {_, info} ->
        %{
          id: inspect(info.id),
          name: inspect(info.name),
          owner: inspect(info.owner),
          memory_bytes: info.memory_bytes,
          size: info.size
        }
      end)

    {handlers, handler_findings} = Diagnostics.TelemetryHandlers.diagnostics()

    metrics = %{
      telemetry_registrations: handlers[:registrations],
      telemetry_duplicate_groups: handlers[:duplicate_groups],
      telemetry_missing_functions: handlers[:missing_functions],
      memory_bytes: vm.memory_bytes.total,
      binary_bytes: vm.memory_bytes.binary,
      container_memory_bytes: get_in(config, [:memory, :used_bytes]),
      container_memory_pct: get_in(config, [:memory, :used_pct]),
      throttled_periods_pct: get_in(config, [:cpu, :window, :throttled_periods_pct]),
      rss_bytes: native.rss_bytes,
      rss_minus_beam_bytes: native.rss_minus_beam_bytes,
      gc_collections: gc.collections,
      gc_reclaimed_bytes: gc.reclaimed_bytes,
      ets_bytes: vm.memory_bytes.ets,
      process_bytes: vm.memory_bytes.processes,
      processes: vm.limits.process_count.used,
      ports: vm.limits.port_count.used,
      atoms: vm.limits.atom_table.used,
      run_queue: vm.run_queue,
      max_mailbox: Enum.max([0 | Enum.map(processes, & &1.message_queue_len)]),
      http_p95_ms: http_p95()
    }

    broker = Diagnostics.RabbitMQ.snapshot()
    pipelines = Diagnostics.Broadway.snapshot(broker)
    postgres = Diagnostics.Postgrex.local()

    alerts =
      for f <-
            Diagnostics.report(vm, %{}, nil, 10, handler_findings ++ VMConfig.findings(config)).findings,
          do: f.type

    alerts =
      if Enum.any?(postgres.pools, &(&1.status == :queued)),
        do: [:pool_queue | alerts],
        else: alerts

    alerts =
      Enum.map(Diagnostics.Broadway.findings(pipelines), fn {_, finding} -> finding.type end) ++
        Enum.map(Diagnostics.RabbitMQ.findings(broker), fn {_, finding} -> finding.type end) ++
        alerts

    restarts = CortexEx.RestartTracker.sample()

    alerts =
      if restarts && (restarts.peak_per_supervisor >= 2 or restarts.intensity_exceeded > 0),
        do: [:supervisor_restarts | alerts],
        else: alerts

    alerts = if metrics.max_mailbox >= 100, do: [:long_mailbox | alerts], else: alerts

    {%{
       id: System.unique_integer([:positive, :monotonic]),
       at: DateTime.utc_now(),
       metrics: metrics,
       alerts: alerts,
       supervisor_restarts: restarts,
       sampled_processes: map_size(counters),
       top_processes: processes,
       vm_config: config,
       telemetry_handlers: handlers,
       top_heaps: Memory.top_heaps(counters, state.top),
       rss_source: native.source,
       top_reductions: reductions,
       postgrex: postgres,
       rabbitmq: broker,
       broadway: Diagnostics.Broadway.summary(pipelines),
       ets_tables: tables
     }, counters, gc, config_snapshot}
  end

  defp http_p95 do
    cutoff = DateTime.add(DateTime.utc_now(), -60)
    events = GenServer.call(CortexEx.RequestTracker, :diagnostic_sample, 50)
    times = for e <- events, DateTime.compare(e.timestamp, cutoff) != :lt, do: e.duration_ms
    if times != [], do: Enum.at(Enum.sort(times), ceil(length(times) * 0.95) - 1)
  catch
    :exit, _ -> nil
  end
end
