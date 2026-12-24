defmodule CortexEx.Prometheus do
  @moduledoc """
  Optional Prometheus text endpoint for the local Flight Recorder.
  The recorder owns a one-entry cache. Scrapes never trigger collection.
  """
  import Plug.Conn

  alias CortexEx.TelemetryOperations

  # Fixed diagnostic label domain. Never derive series names or labels from sample data.
  @alerts ~w(atom_table process_count port_count run_queue
    container_memory_pressure cgroup_oom_kill cpu_throttling long_mailbox supervisor_restarts
    telemetry_duplicate_handler telemetry_missing_function telemetry_handler_failure
    telemetry_handler_growth memory_growth binary_growth rss_gap_growth http_latency_growth
    mailbox_growth ets_growth heap_growth pool_queue pool_queue_growth pool_saturation
    rabbitmq_resource_alarm rabbitmq_no_consumers rabbitmq_dead_letters
    rabbitmq_slow_consumers rabbitmq_unacknowledged rabbitmq_backlog rabbitmq_redeliveries
    broadway_failures broadway_latency broadway_mailbox broadway_queue_pressure)a

  @fields [
    {:memory_bytes, "Total BEAM memory in bytes."},
    {:binary_bytes, "BEAM binary memory in bytes."},
    {:ets_bytes, "BEAM ETS memory in bytes."},
    {:process_bytes, "BEAM process memory in bytes."},
    {:rss_bytes, "Resident memory in bytes."},
    {:container_memory_bytes, "Container memory usage in bytes."},
    {:processes, "BEAM process count."},
    {:ports, "BEAM port count."},
    {:atoms, "BEAM atom count."},
    {:run_queue, "Normal scheduler run queue length."},
    {:max_mailbox, "Largest sampled mailbox in messages."},
    {:telemetry_registrations, "Registered Telemetry handlers."}
  ]

  defp config, do: Application.get_env(:cortex_ex, :prometheus, [])

  @doc false
  def enabled?, do: config()[:enabled] == true

  @doc false
  def init_cache do
    if enabled?() and Process.whereis(CortexEx.Recorder) == self() do
      TelemetryOperations.validate!(config()[:operations] || %{})
      :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    end
  end

  @doc false
  def clear(nil), do: :ok
  def clear(cache), do: :ets.delete(cache, :sample)

  @doc false
  def publish(nil, _, _, _), do: :ok

  def publish(cache, sample, collected, interval) do
    expires = collected + min(3 * interval, 180_000)
    aliases = TelemetryOperations.validate!(config()[:operations] || %{})
    rows = TelemetryOperations.export(aliases)
    body = IO.iodata_to_binary([render(sample), operations(rows)])
    :ets.insert(cache, {:sample, expires, body})
  rescue
    # A malformed observation must not take down the recorder or retain old data.
    _ -> clear(cache)
  end

  @doc false
  def serve(conn) do
    opts = config()
    token = opts[:token]
    conn = put_resp_header(conn, "cache-control", "no-store")

    cond do
      opts[:enabled] != true or not is_binary(token) or byte_size(token) < 32 ->
        send_resp(conn, 404, "")

      conn.method != "GET" ->
        conn |> put_resp_header("allow", "GET") |> send_resp(405, "")

      not authorized?(get_req_header(conn, "authorization"), token) ->
        conn |> put_resp_header("www-authenticate", "Bearer") |> send_resp(401, "")

      true ->
        conn |> put_resp_content_type("text/plain; version=0.0.4") |> send_resp(200, scrape())
    end
    |> halt()
  end

  defp authorized?(["Bearer " <> supplied], token),
    do: Plug.Crypto.secure_compare(supplied, token)

  defp authorized?(_, _), do: false

  defp scrape do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(__MODULE__, :sample) do
      [{:sample, expires, body}] when now < expires -> body
      _ -> health(0)
    end
  rescue
    ArgumentError -> health(0)
  end

  defp health(value),
    do: metric(:recorder_sample_fresh, "Whether a recent recorder sample is available.", value)

  @doc false
  def render(sample) do
    m = sample.metrics

    [
      health(1),
      metric(
        :recorder_sample_timestamp_seconds,
        "Unix time of the last sample.",
        DateTime.to_unix(sample.at)
      ),
      metric(:sampled_processes, "Processes observed by the recorder.", sample.sampled_processes),
      for({key, help} <- @fields, do: metric(key, help, m[key])),
      metric(:gc_collections_total, "BEAM garbage collections.", m[:gc_collections], :counter),
      metric(
        :gc_reclaimed_bytes_total,
        "Bytes reclaimed by BEAM garbage collection.",
        m[:gc_reclaimed_bytes],
        :counter
      ),
      metric(
        :http_duration_p95_seconds,
        "P95 of retained HTTP requests in the last minute.",
        seconds(m[:http_p95_ms])
      ),
      postgres(sample.postgrex),
      rabbitmq(sample.rabbitmq),
      broadway(sample.broadway),
      header(
        :diagnostic_active,
        "Whether the recorder reported this diagnostic in the last sample.",
        :gauge
      ),
      for type <- @alerts do
        [
          "cortex_ex_diagnostic_active{type=\"",
          Atom.to_string(type),
          "\"} ",
          if(type in sample.alerts, do: "1", else: "0"),
          "\n"
        ]
      end
    ]
    |> IO.iodata_to_binary()
  end

  defp operations([]), do: []

  defp operations(rows) do
    fields = [
      {:operation_observations, :count, "Timed observations in the retained minute."},
      {:operation_errors, :errors, "Failed observations in the retained minute."},
      {:operation_duration_p50_seconds, :p50_ms, "Median duration in the retained minute."},
      {:operation_duration_p95_seconds, :p95_ms, "P95 duration in the retained minute."},
      {:operation_duration_p99_seconds, :p99_ms, "P99 duration in the retained minute."}
    ]

    for {name, field, help} <- fields do
      lines =
        for {label, stats} <- rows do
          value = if field in [:count, :errors], do: stats[field], else: seconds(stats[field])

          [
            "cortex_ex_",
            Atom.to_string(name),
            "{operation=\"",
            label,
            "\"} ",
            to_string(value),
            "\n"
          ]
        end

      [header(name, help, :gauge), lines]
    end
  end

  defp seconds(ms) when is_number(ms), do: ms / 1000
  defp seconds(_), do: nil

  defp postgres(%{pools: pools, omitted: omitted}) do
    [
      metric(
        :postgres_pools_unavailable,
        "Omitted or unavailable pool partitions.",
        omitted + Enum.count(pools, &(&1.status == :unavailable))
      ),
      metric(
        :pool_queue_length,
        "Total waiting checkouts across observed pool partitions.",
        sum(pools, :waiting)
      ),
      metric(
        :pool_ready_connections,
        "Total idle connections across observed pool partitions.",
        sum(pools, :ready)
      )
    ]
  end

  defp rabbitmq(data) do
    rows = Map.get(data, :queues, [])

    [
      metric(
        :rabbitmq_complete,
        "Whether RabbitMQ reported a complete sample.",
        flag(data.status == :ok)
      ),
      metric(
        :rabbitmq_messages_ready,
        "Ready messages across observed queues.",
        sum(rows, :messages_ready)
      ),
      metric(
        :rabbitmq_messages_unacknowledged,
        "Unacknowledged messages across observed queues.",
        sum(rows, :messages_unacknowledged)
      ),
      metric(
        :rabbitmq_consumers,
        "Consumer registrations across observed queues.",
        sum(rows, :consumers)
      )
    ]
  end

  defp broadway(data) do
    rows = Enum.map(data.pipelines, & &1.metrics)

    [
      metric(
        :broadway_complete,
        "Whether Broadway reported a complete sample.",
        flag(data.status == :ok)
      ),
      metric(
        :broadway_failed_messages,
        "Failures in the current Broadway observation windows.",
        sum(rows, :failed)
      ),
      metric(
        :broadway_successful_messages,
        "Successes in the current Broadway observation windows.",
        sum(rows, :successful)
      )
    ]
  end

  defp flag(true), do: 1
  defp flag(false), do: 0

  defp sum([], _), do: nil

  defp sum(rows, key) do
    values = Enum.map(rows, & &1[key])
    if Enum.all?(values, &is_number/1), do: Enum.sum(values)
  end

  defp metric(name, help, value, type \\ :gauge)

  defp metric(name, help, value, type) when is_number(value) do
    [header(name, help, type), "cortex_ex_", Atom.to_string(name), " ", to_string(value), "\n"]
  end

  defp metric(_, _, _, _), do: []

  defp header(name, help, type) do
    key = "cortex_ex_" <> Atom.to_string(name)
    ["# HELP ", key, " ", help, "\n# TYPE ", key, " ", Atom.to_string(type), "\n"]
  end
end
