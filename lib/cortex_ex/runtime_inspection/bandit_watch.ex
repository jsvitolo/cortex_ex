defmodule CortexEx.RuntimeInspection.BanditWatch do
  @moduledoc false
  alias CortexEx.Diagnostics.{HTTPServer, PhoenixHealth}
  alias CortexEx.RuntimeInspection.Observer

  @events [
    [:thousand_island, :connection, :start],
    [:thousand_island, :connection, :stop],
    [:thousand_island, :acceptor, :spawn_error],
    [:thousand_island, :acceptor, :emfile],
    [:thousand_island, :acceptor, :accept_error],
    [:thousand_island, :acceptor, :econnaborted],
    [:phoenix, :endpoint, :stop],
    [:phoenix, :channel_joined],
    [:phoenix, :channel_handled_in]
  ]
  @keys ~w(opened closed possible_refusals spawn_errors fd_exhaustion accept_errors aborted endpoint_stops slow_endpoints channel_joins channel_messages slow_channel_events)a

  def run(duration) do
    counters = :atomics.new(length(@keys), [])
    before = HTTPServer.snapshot()

    with {:ok, {from, to}} <-
           Observer.run(__MODULE__, @events, &__MODULE__.event/4, counters, duration, fn ->
             start = DateTime.utc_now()
             Process.sleep(duration)
             {start, DateTime.utc_now()}
           end) do
      counts = Map.new(Enum.with_index(@keys, 1), fn {k, i} -> {k, :atomics.get(counters, i)} end)

      {:ok,
       %{
         scope: :node,
         elapsed_ms: DateTime.diff(to, from, :millisecond),
         before: before,
         after: HTTPServer.snapshot(),
         events: counts,
         requests: PhoenixHealth.requests(from, to),
         interpretation:
           "Unclassified spawn errors may indicate connection limits. Events cover all local listeners. Time overlap does not establish causality."
       }}
    end
  end

  # Run synchronously in the emitter. Never copy connection, socket or topic metadata.
  def event([:thousand_island, :connection, :start], _, _, c), do: add(c, :opened)
  def event([:thousand_island, :connection, :stop], _, _, c), do: add(c, :closed)

  def event([:thousand_island, :acceptor, :spawn_error], %{error: _}, _, c),
    do: add(c, :spawn_errors)

  def event([:thousand_island, :acceptor, :spawn_error], _, _, c), do: add(c, :possible_refusals)
  def event([:thousand_island, :acceptor, :emfile], _, _, c), do: add(c, :fd_exhaustion)
  def event([:thousand_island, :acceptor, :accept_error], _, _, c), do: add(c, :accept_errors)
  def event([:thousand_island, :acceptor, :econnaborted], _, _, c), do: add(c, :aborted)

  def event([:phoenix, :endpoint, :stop], m, _, c) do
    add(c, :endpoint_stops)
    if slow?(m), do: add(c, :slow_endpoints)
    :ok
  end

  def event([:phoenix, kind], m, _, c) do
    add(c, if(kind == :channel_joined, do: :channel_joins, else: :channel_messages))
    if slow?(m), do: add(c, :slow_channel_events)
    :ok
  end

  defp slow?(%{duration: n}) when is_integer(n),
    do: System.convert_time_unit(n, :native, :millisecond) >= 500

  defp slow?(_), do: false

  for {key, i} <- Enum.with_index(@keys, 1) do
    defp add(c, unquote(key)), do: :atomics.add(c, unquote(i), 1)
  end
end
