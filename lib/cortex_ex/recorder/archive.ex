defmodule CortexEx.Recorder.Archive do
  @moduledoc false
  use GenServer
  alias CortexEx.Recorder.IncidentStore
  @compile {:no_warn_undefined, IncidentStore}

  def children do
    opts = Application.get_env(:cortex_ex, :persistence, [])

    if opts[:enabled] == true do
      [{Task.Supervisor, name: __MODULE__.Tasks}, {__MODULE__, opts}]
    else
      []
    end
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    config = %{
      repo: opts[:repo] || Application.get_env(:cortex_ex, :repo),
      prefix: opts[:prefix],
      node: Keyword.get(opts, :node, Atom.to_string(node())),
      version: Keyword.get(opts, :version, System.get_env("RELEASE_VSN", "unknown")),
      snapshots: Keyword.get(opts, :snapshots, false),
      incident_days: Keyword.get(opts, :incident_days, 30),
      snapshot_days: Keyword.get(opts, :snapshot_days, 1),
      capacity: Keyword.get(opts, :capacity, 100),
      batch_size: Keyword.get(opts, :batch_size, 10),
      interval: Keyword.get(opts, :flush_interval_ms, 5000)
    }

    unless Code.ensure_loaded?(IncidentStore) and is_atom(config.repo) and
             Code.ensure_loaded?(config.repo) and
             config.repo.__adapter__() == Ecto.Adapters.Postgres and
             valid_name?(config.node) and valid_name?(config.version) and
             (config.prefix == nil or valid_name?(config.prefix)) and is_boolean(config.snapshots) and
             config.incident_days in 1..365 and config.snapshot_days in 1..365 and
             config.capacity in 1..1000 and config.batch_size in 1..100 and
             config.interval in 100..60_000 do
      raise ArgumentError, "invalid CortexEx persistence configuration or missing PostgreSQL repo"
    end

    Process.flag(:trap_exit, true)
    Process.send_after(self(), :tick, config.interval)

    {:ok,
     %{
       config: config,
       pending: :queue.new(),
       task: nil,
       prune_at: nil,
       saved: 0,
       dropped: 0,
       failures: 0,
       last_error: nil
     }}
  end

  def valid_name?(s),
    do: is_binary(s) and byte_size(s) in 1..255 and String.valid?(s) and String.trim(s) != ""

  # Called only by the local recorder. Project evidence before sending anything.
  def capture(sample, previous) do
    if pid = Process.whereis(__MODULE__) do
      new = sample.alerts -- if(previous, do: previous.alerts, else: [])
      kind = if new == [], do: "snapshot", else: "incident"

      summary = %{
        alerts: sample.alerts,
        new_alerts: new,
        sampled_processes: sample.sampled_processes,
        metrics: metrics(sample)
      }

      evidence = %{
        previous: if(previous, do: %{captured_at: previous.at, metrics: metrics(previous)}),
        supervisor_restarts:
          numbers(sample[:supervisor_restarts] || %{}, [
            :terminations,
            :peak_per_supervisor,
            :intensity_exceeded
          ]),
        mailboxes: top(sample.top_processes, [:message_queue_len, :memory_bytes]),
        heaps: top(sample.top_heaps, [:heap_bytes]),
        reductions: top(sample.top_reductions, [:reductions_per_second, :share]),
        tables: top(sample.ets_tables, [:size, :memory_bytes]),
        pools:
          top(Enum.sort_by(sample.postgrex.pools, &(&1[:waiting] || 0), :desc), [
            :partition,
            :observed_reconnects,
            :compared_connections,
            :ready,
            :waiting
          ]),
        queues:
          top(
            Enum.sort_by(
              Map.get(sample.rabbitmq, :queues, []),
              &((&1[:messages_ready] || 0) + (&1[:messages_unacknowledged] || 0)),
              :desc
            ),
            [
              :messages_ready,
              :messages_unacknowledged,
              :consumers
            ]
          ),
        pipelines:
          top(
            sample.broadway.pipelines
            |> Enum.map(& &1.metrics)
            |> Enum.sort_by(& &1.failed, :desc),
            [:successful, :failed]
          ),
        trends:
          for(
            t <- Enum.take(sample.trends, 20),
            do: %{type: t.type, delta: t.delta, values: t.values}
          )
      }

      GenServer.cast(
        pid,
        {:sample, %{captured_at: sample.at, kind: kind, summary: summary, evidence: evidence}}
      )
    end

    :ok
  end

  defp metrics(sample) do
    numbers(
      sample.metrics,
      ~w(memory_bytes rss_bytes binary_bytes ets_bytes processes ports atoms run_queue max_mailbox http_p95_ms)a
    )
  end

  defp top(items, fields), do: Enum.map(Enum.take(items, 10), &numbers(&1, fields))

  defp numbers(map, fields),
    do: map |> Map.take(fields) |> Map.filter(fn {_, v} -> is_number(v) end)

  def read(args) do
    case Process.whereis(__MODULE__) do
      nil ->
        {:error, "Incident persistence disabled"}

      pid ->
        config = GenServer.call(pid, :config, 500)
        IncidentStore.read(config, args)
    end
  rescue
    _ -> {:error, "Incident storage unavailable"}
  catch
    :exit, _ -> {:error, "Incident storage unavailable"}
  end

  def status do
    if pid = Process.whereis(__MODULE__),
      do: GenServer.call(pid, :status, 500),
      else: %{enabled: false}
  catch
    :exit, _ -> %{enabled: true, available: false}
  end

  @impl true
  def handle_call(:config, _, state), do: {:reply, state.config, state}

  def handle_call(:status, _, state) do
    status = Map.take(state, [:saved, :dropped, :failures, :last_error])

    {:reply,
     Map.merge(status, %{
       enabled: true,
       queued: :queue.len(state.pending),
       capacity: state.config.capacity,
       node: state.config.node,
       version: state.config.version
     }), state}
  end

  @impl true
  def handle_cast({:sample, row}, state) do
    c = state.config

    cond do
      row.kind == "snapshot" and not c.snapshots ->
        {:noreply, state}

      :queue.len(state.pending) >= c.capacity ->
        {:noreply, %{state | dropped: state.dropped + 1}}

      true ->
        days = if row.kind == "incident", do: c.incident_days, else: c.snapshot_days

        row =
          Map.merge(row, %{
            id: IncidentStore.id(),
            node: c.node,
            version: c.version,
            expires_at: DateTime.add(row.captured_at, days, :day)
          })

        {:noreply, %{state | pending: :queue.in(row, state.pending)}}
    end
  end

  # A single supervised task handles SQL. Keep its batch in the bounded queue
  # until acknowledged, so retries reuse the same IDs after ambiguous commits.
  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.config.interval)
    {:noreply, flush(state)}
  end

  def handle_info({ref, {written, pruned, error}}, %{task: ref} = state) do
    Process.demonitor(ref, [:flush])
    {_, pending} = :queue.split(written, state.pending)
    deadline = if pruned, do: now() + 60_000, else: state.prune_at

    {:noreply,
     %{
       state
       | task: nil,
         pending: pending,
         prune_at: deadline,
         saved: state.saved + written,
         failures: state.failures + if(error, do: 1, else: 0),
         last_error: error
     }}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: ref} = state) do
    {:noreply, %{state | task: nil, failures: state.failures + 1, last_error: :worker_failed}}
  end

  defp flush(%{task: nil} = state) do
    config = state.config
    prune = state.prune_at == nil or now() >= state.prune_at
    count = min(:queue.len(state.pending), config.batch_size)

    if prune or count > 0 do
      {batch, _} = :queue.split(count, state.pending)

      task =
        Task.Supervisor.async_nolink(__MODULE__.Tasks, fn ->
          written =
            if count > 0 and safe(fn -> IncidentStore.write(config, :queue.to_list(batch)) end),
              do: count,
              else: 0

          pruned = prune and safe(fn -> IncidentStore.prune(config) end)

          error =
            cond do
              written != count -> :write_failed
              prune and not pruned -> :cleanup_failed
              true -> nil
            end

          {written, pruned, error}
        end)

      %{state | task: task.ref}
    else
      state
    end
  end

  defp flush(state), do: state

  # The host repo may already be stopped. Drain in bounded chunks only while
  # it is available. UUIDs also protect against an overlapping in-flight write.
  @impl true
  def terminate(reason, state) when reason in [:shutdown, :normal] do
    deadline = now() + 2000

    state.pending
    |> :queue.to_list()
    |> Enum.chunk_every(state.config.batch_size)
    |> Enum.reduce_while(:ok, fn batch, _ ->
      if now() < deadline and safe(fn -> IncidentStore.write(state.config, batch) end),
        do: {:cont, :ok},
        else: {:halt, :ok}
    end)
  end

  def terminate(_, _), do: :ok

  defp safe(fun) do
    fun.()
    true
  catch
    _, _ -> false
  end

  defp now, do: System.monotonic_time(:millisecond)
end
