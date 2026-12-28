defmodule CortexEx.Diagnostics.EMQX do
  @moduledoc false
  use GenServer
  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.EMQX.Client

  @interval 10_000

  def start_link(_) do
    if Application.get_env(:cortex_ex, :emqx),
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
  def handle_info(:poll, previous) do
    result = Client.collect(Application.get_env(:cortex_ex, :emqx, []))
    now = System.monotonic_time(:millisecond)

    {report, next} =
      case result do
        {:ok, source, data} ->
          window = changes(previous, source, data.counters, now)
          {Map.merge(data, window), {source, data.counters, now}}

        {:error, reason} ->
          {%{status: :unavailable, reason: reason}, nil}
      end

    :ets.insert(__MODULE__, {:latest, now, Map.put(report, :sampled_at, DateTime.utc_now())})
    Process.send_after(self(), :poll, @interval)
    {:noreply, next}
  end

  # Never compare counters across broker changes, outages or resets.
  defp changes({source, previous, at}, source, current, now) when now - at < 2 * @interval do
    deltas =
      for {key, n} <- current,
          Map.has_key?(previous, key),
          into: %{},
          do: {key, n - previous[key]}

    if Enum.any?(deltas, fn {_, n} -> n < 0 end) do
      %{window_ms: nil, changes: %{}, baseline: :reset}
    else
      %{window_ms: now - at, changes: deltas, baseline: :ready}
    end
  end

  defp changes(_, _, _, _), do: %{window_ms: nil, changes: %{}, baseline: :warming_up}

  def snapshot do
    case :ets.lookup(__MODULE__, :latest) do
      [{_, time, report}] ->
        if System.monotonic_time(:millisecond) - time < 2 * @interval,
          do: report,
          else: %{status: :unavailable, reason: :stale}

      [] ->
        %{status: :unavailable, reason: :warming_up}
    end
  rescue
    ArgumentError ->
      if Application.get_env(:cortex_ex, :emqx),
        do: %{status: :unavailable, reason: :collector_down},
        else: %{status: :disabled}
  end

  def findings(%{changes: changes, window_ms: duration}) do
    for {key, type, critical, action} <- [
          {:queue_full, :emqx_queue_full, true,
           "Check subscriber delivery speed and session queue limits."},
          {:session_takeovers, :emqx_session_takeover, false,
           "Check for normal session resumption before investigating duplicate client IDs."},
          {:overload_timeouts, :emqx_overload, true,
           "Check broker load and overload protection timeouts."},
          {:overload_new_connections, :emqx_overload, true,
           "Check broker capacity and incoming connection pressure."},
          {:delivery_dropped, :emqx_delivery_dropped, false,
           "Check delivery expiry, packet sizes and subscriber availability."}
        ],
        n = changes[key],
        is_integer(n) and n > 0,
        not (key == :delivery_dropped and n == changes[:queue_full]) do
      Diagnostics.finding(
        type,
        critical,
        %{metric: key, increase: n, window_ms: duration},
        action,
        n
      )
    end
  end

  def findings(_), do: []
end
