defmodule CortexEx.Diagnostics.RabbitMQ do
  @moduledoc false
  use GenServer
  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.RabbitMQ.Client

  @interval 10_000

  def start_link(_) do
    if Application.get_env(:cortex_ex, :rabbitmq),
      do: GenServer.start_link(__MODULE__, [], name: __MODULE__),
      else: :ignore
  end

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected])
    {:ok, nil, {:continue, :poll}}
  end

  @impl true
  def handle_continue(:poll, state), do: handle_info(:poll, state)

  @impl true
  def handle_info(:poll, state) do
    data = Client.collect(Application.get_env(:cortex_ex, :rabbitmq, []))

    :ets.insert(
      __MODULE__,
      {:latest, System.monotonic_time(:millisecond),
       Map.put(data, :sampled_at, DateTime.utc_now())}
    )

    Process.send_after(self(), :poll, @interval)
    # Drop the decoded response instead of keeping it on the heap until the next poll.
    {:noreply, state, :hibernate}
  end

  # Never put an HTTP request on the recorder or diagnose critical path.
  def snapshot do
    case :ets.lookup(__MODULE__, :latest) do
      [{_, at, data}] ->
        if System.monotonic_time(:millisecond) - at < 2 * @interval,
          do: data,
          else: %{status: :unavailable, reason: :stale}

      [] ->
        %{status: :unavailable, reason: :warming_up}
    end
  rescue
    ArgumentError ->
      if Application.get_env(:cortex_ex, :rabbitmq),
        do: %{status: :unavailable, reason: :collector_down},
        else: %{status: :disabled}
  end

  def summary(data), do: Map.drop(data, [:queues])

  def findings(%{queues: queues, alarms: alarms}) do
    resources =
      for {key, true} <- alarms || %{} do
        Diagnostics.finding(
          :rabbitmq_resource_alarm,
          true,
          %{resource: key},
          "Check broker disk and memory limits. A resource alarm can block publishers.",
          10
        )
      end

    resources ++ Enum.flat_map(queues, &queue_findings/1)
  end

  def findings(_), do: []

  defp queue_findings(q) do
    ready = q.messages_ready
    pending = q.messages_unacknowledged

    conditions = [
      {not q.dead_letter and q.consumers == 0 and is_integer(ready) and ready > 0,
       :rabbitmq_no_consumers, true, "Check consumer availability and queue bindings."},
      {q.dead_letter and is_integer(ready) and ready > 0, :rabbitmq_dead_letters, false,
       "Review rejected messages and retry policy before replaying."},
      {is_integer(q.consumers) and q.consumers > 0 and is_integer(ready) and ready > 0 and
         is_integer(pending) and pending > 0 and q.ack_rate == 0, :rabbitmq_slow_consumers, false,
       "No recent acknowledgements despite work in flight. Confirm processing latency over multiple samples."},
      {is_integer(pending) and pending >= 100, :rabbitmq_unacknowledged, false,
       "Compare consumer processing latency, acknowledgements and prefetch."},
      {is_integer(ready) and ready > 0 and is_number(q.publish_rate) and is_number(q.deliver_rate) and
         q.publish_rate > q.deliver_rate, :rabbitmq_backlog, false,
       "Publishing exceeds delivery. Compare queue history and consumer capacity."},
      {is_number(q.redeliver_rate) and is_number(q.deliver_rate) and q.deliver_rate > 0 and
         q.redeliver_rate >= 0.2 * q.deliver_rate, :rabbitmq_redeliveries, false,
       "Check consumer failures and repeated requeues."}
    ]

    for {true, type, critical, action} <- conditions do
      Diagnostics.finding(type, critical, q, action, max(ready || 0, pending || 0))
    end
  end
end
