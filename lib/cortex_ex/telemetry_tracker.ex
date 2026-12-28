defmodule CortexEx.TelemetryTracker do
  @moduledoc false
  use GenServer

  alias CortexEx.{RingBuffer, TelemetryOperations}

  @max_size 2000
  @handler_id :cortex_ex_telemetry_tracker

  # Events we attach to. We try to attach to all of them but any that don't
  # exist in the host app simply never fire.
  @default_events [
    [:phoenix, :endpoint, :stop],
    [:phoenix, :controller, :dispatch, :stop],
    [:phoenix, :live_view, :render, :stop],
    [:phoenix, :live_view, :mount, :stop],
    [:phoenix, :live_view, :handle_params, :stop],
    [:phoenix, :live_view, :handle_event, :stop],
    [:phoenix, :router_dispatch, :stop],
    [:phoenix, :router_dispatch, :exception],
    [:finch, :request, :stop],
    [:finch, :request, :exception],
    [:ecto, :repo, :query],
    [:oban, :job, :stop],
    [:oban, :job, :exception]
  ]

  # -- Public API --

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Attach telemetry handlers. Called automatically at init but can be re-invoked
  to re-attach after detach or in tests.
  """
  def attach do
    GenServer.call(__MODULE__, :attach)
  end

  @doc """
  Detach telemetry handlers.
  """
  def detach do
    GenServer.call(__MODULE__, :detach)
  end

  @doc """
  Manually record an event (primarily for testing or custom event forwarding).
  """
  # Project in the emitting process. Never send a socket, assigns, params
  # or user-supplied event names to the shared tracker.
  def record([:phoenix, :live_view, callback, :stop] = name, %{duration: duration}, %{
        socket: %{view: view}
      })
      when callback in [:mount, :handle_params, :handle_event, :render] and is_atom(view) and
             not is_nil(view) and is_integer(duration) and duration >= 0 do
    {:memory, bytes} = Process.info(self(), :memory)
    meta = %{view: view, pid: inspect(self()), memory_bytes: bytes}
    GenServer.cast(__MODULE__, {:entry, build_entry(name, %{duration: duration}, meta)})
  end

  def record([:phoenix, :live_view | _], _, _), do: :ok

  def record([:oban, :job, event] = name, measurements, meta) when event in [:stop, :exception] do
    case TelemetryOperations.project(name, measurements, meta) do
      {{:job, worker}, duration, _} = operation ->
        job = meta[:job] || %{}
        queue = meta[:queue] || Map.get(job, :queue)
        attempt = meta[:attempt] || Map.get(job, :attempt)

        instance =
          case meta[:conf] do
            %{name: id} -> CortexEx.Diagnostics.ObanQueues.instance(id)
            _ -> nil
          end

        label =
          if is_binary(queue) and byte_size(queue) in 1..256 and String.valid?(queue),
            do: :binary.copy(queue)

        data = %{
          instance: instance,
          queue: label,
          worker: worker,
          retry: is_integer(attempt) and attempt > 1
        }

        GenServer.cast(__MODULE__, {:oban_event, name, duration, operation, data})

      _ ->
        :ok
    end
  end

  def record(event_name, measurements, metadata) do
    name = Enum.map(List.wrap(event_name), &to_atom_safe/1)

    if List.last(name) == :query do
      entry = CortexEx.Diagnostics.EctoQueries.project(name, measurements, metadata)
      GenServer.cast(__MODULE__, {:query, entry})
    else
      # Metadata may hold a whole conn or socket. Reduce it before the message copy.
      GenServer.cast(__MODULE__, {:entry, build_entry(name, measurements, metadata)})
    end
  end

  @doc """
  Return recent events, optionally filtered by event name prefix.

  `event_filter` can be:
    - `nil` → all events
    - a list like `[:phoenix, :endpoint]` → match events whose name starts with this prefix
    - a string like `"phoenix.endpoint"` → same semantics, dotted form
  """
  def get_metrics(event_filter \\ nil, limit \\ 100) do
    GenServer.call(__MODULE__, {:get_metrics, event_filter, limit})
  end

  @doc """
  Return Ecto query events whose total duration exceeded `threshold_ms`.
  """
  def get_slow_queries(threshold_ms \\ 100) do
    GenServer.call(__MODULE__, {:slow_queries, threshold_ms})
  end

  @doc """
  Return Phoenix endpoint/controller events whose duration exceeded `threshold_ms`.
  """
  def get_slow_requests(threshold_ms \\ 500) do
    GenServer.call(__MODULE__, {:slow_requests, threshold_ms})
  end

  @doc false
  def operation_sample(prefix, seconds) do
    GenServer.call(__MODULE__, {:operation_sample, prefix, seconds}, 100)
  end

  def clear do
    GenServer.call(__MODULE__, :clear)
  end

  # -- GenServer callbacks --

  @impl true
  def init(opts) do
    CortexEx.PubSub.init()
    max_size = Keyword.get(opts, :max_size, @max_size)

    state = %{
      events: RingBuffer.new(__MODULE__, max_size),
      max_size: max_size,
      attached?: false
    }

    state =
      if telemetry_available?() do
        do_attach(state)
      else
        state
      end

    {:ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.attached? do
      do_detach()
    end

    :ok
  end

  @impl true
  def handle_call(:diagnostic_sample, _from, state) do
    events =
      for e <- RingBuffer.stream(state.events),
          {source, duration} <- slow_event(e),
          do: %{
            timestamp: e.timestamp,
            source: source,
            duration_ms: System.convert_time_unit(duration, :native, :millisecond)
          }

    {:reply, events, state, :hibernate}
  end

  def handle_call(:attach, _from, state) do
    if telemetry_available?() do
      new_state = do_attach(state)
      {:reply, :ok, new_state}
    else
      {:reply, {:error, :telemetry_unavailable}, state}
    end
  end

  def handle_call(:detach, _from, state) do
    if state.attached?, do: do_detach()
    {:reply, :ok, %{state | attached?: false}}
  end

  def handle_call({:ecto_sample, seconds}, _, state) do
    recent = recent(state, seconds)
    samples = for %{ecto: sample} <- recent, do: sample
    {:reply, {samples, length(recent) == state.max_size, state.attached?}, state, :hibernate}
  end

  def handle_call({:oban_sample, seconds}, _, state) do
    recent = recent(state, seconds)

    events =
      for %{
            operation: {{:job, _}, _, _},
            metadata: %{instance: name, queue: q, retry: _, worker: _}
          } = e <- recent,
          is_binary(name),
          is_binary(q),
          do: e

    {:reply, {events, length(recent) == state.max_size, state.attached?}, state, :hibernate}
  end

  def handle_call({:live_view_sample, seconds}, _, state) do
    recent = recent(state, seconds)

    events =
      for %{
            name: [:phoenix, :live_view, callback, :stop],
            measurements: %{duration: duration},
            metadata: %{pid: pid, view: view, memory_bytes: bytes}
          } <- recent,
          callback in [:mount, :render, :handle_event, :handle_params],
          is_integer(duration),
          is_binary(pid),
          is_atom(view),
          is_integer(bytes),
          do: %{callback: callback, duration: duration, pid: pid, view: view, memory_bytes: bytes}

    {:reply, {events, length(recent) == state.max_size, state.attached?}, state, :hibernate}
  end

  def handle_call({:operation_sample, prefix, seconds}, _, state) do
    recent = recent(state, seconds)

    samples =
      for e <- filter_by_event(recent, normalize_filter(prefix)),
          e.operation != nil,
          do: e.operation

    {:reply, {samples, length(recent) == state.max_size}, state, :hibernate}
  end

  def handle_call({:get_metrics, event_filter, limit}, _from, state) do
    filter = normalize_filter(event_filter)

    result =
      state.events
      |> RingBuffer.stream()
      |> filter_by_event(filter)
      |> Enum.take(limit)
      |> Enum.map(&Map.drop(&1, [:operation, :ecto]))

    {:reply, result, state, :hibernate}
  end

  def handle_call({:slow_queries, threshold_ms}, _from, state) do
    threshold_native = ms_to_native(threshold_ms)

    result =
      state.events
      |> RingBuffer.stream()
      |> Enum.filter(fn e ->
        ecto_query_event?(e.name) and total_duration_native(e.measurements) >= threshold_native
      end)

    {:reply, result, state, :hibernate}
  end

  def handle_call({:slow_requests, threshold_ms}, _from, state) do
    threshold_native = ms_to_native(threshold_ms)

    result =
      state.events
      |> RingBuffer.stream()
      |> Enum.filter(fn e ->
        http_event?(e.name) and
          native_duration(e.measurements) >= threshold_native
      end)

    {:reply, result, state, :hibernate}
  end

  def handle_call(:clear, _from, state) do
    CortexEx.PubSub.clear()
    {:reply, :ok, %{state | events: RingBuffer.clear(state.events)}}
  end

  @impl true
  def handle_cast({:entry, entry}, state) do
    store_event(state, Map.put(entry, :timestamp, DateTime.utc_now()))
  end

  def handle_cast({:query, projected}, state),
    do: store_event(state, CortexEx.Diagnostics.EctoQueries.entry(projected))

  def handle_cast({:oban_event, name, duration, operation, data}, state) do
    store_event(state, %{
      name: name,
      operation: operation,
      measurements: %{duration: duration},
      metadata: data,
      timestamp: DateTime.utc_now()
    })
  end

  def handle_cast({:projected, name, operation}, state) do
    store_event(state, compact(name, operation))
  end

  defp store_event(state, entry) do
    {:noreply, %{state | events: RingBuffer.push(state.events, entry)}}
  end

  # -- :telemetry handler callback --

  # Invoked by :telemetry on each attached event. Must be a 4-arity function.
  # We wrap everything in try/catch so an unexpected event structure never
  # crashes the emitting process.
  def handle_event(event_name, measurements, metadata, _config) do
    try do
      # Keep request/response bodies and exception stacks out of the tracker mailbox.
      case event_name do
        [:finch, :request, _] ->
          project_event(event_name, measurements, metadata)

        [:phoenix, :router_dispatch, :exception] ->
          project_event(event_name, measurements, metadata)

        _ ->
          record(event_name, measurements, metadata)
      end
    catch
      _, _ -> :ok
    end

    :ok
  end

  # -- Private helpers --

  defp recent(state, seconds) do
    cutoff = DateTime.add(DateTime.utc_now(), -seconds, :second)

    state.events
    |> RingBuffer.stream()
    |> Enum.take_while(&(DateTime.compare(&1.timestamp, cutoff) != :lt))
  end

  defp project_event(name, m, meta) do
    operation = TelemetryOperations.project(name, m, meta)
    GenServer.cast(__MODULE__, {:projected, name, operation})
  end

  defp telemetry_available? do
    Code.ensure_loaded?(:telemetry) and function_exported?(:telemetry, :attach_many, 4)
  end

  defp do_attach(%{attached?: true} = state), do: state

  defp do_attach(state) do
    # Detach first in case a stale handler exists (safe no-op otherwise)
    do_detach()

    try do
      extra =
        for prefix <- Application.get_env(:cortex_ex, :ecto_telemetry_prefixes, []),
            is_list(prefix),
            prefix != [],
            Enum.all?(prefix, &is_atom/1),
            do: prefix ++ [:query]

      :ok =
        :telemetry.attach_many(
          @handler_id,
          Enum.uniq(@default_events ++ extra),
          &__MODULE__.handle_event/4,
          %{}
        )

      %{state | attached?: true}
    rescue
      _ -> state
    catch
      _, _ -> state
    end
  end

  defp do_detach do
    if telemetry_available?() do
      try do
        :telemetry.detach(@handler_id)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    else
      :ok
    end
  end

  defp build_entry(event_name, measurements, metadata) do
    %{
      name: event_name,
      operation: TelemetryOperations.project(event_name, measurements, metadata),
      measurements: sanitize_measurements(measurements),
      metadata: sanitize_metadata(metadata)
    }
  end

  defp compact(name, operation) do
    {m, meta} =
      case operation do
        nil -> {%{}, %{}}
        {{_, key}, duration, failed} -> {%{duration: duration}, %{operation: key, failed: failed}}
      end

    %{
      name: name,
      operation: operation,
      measurements: m,
      metadata: meta,
      timestamp: DateTime.utc_now()
    }
  end

  defp to_atom_safe(v) when is_binary(v) do
    String.to_existing_atom(v)
  rescue
    ArgumentError -> v
  end

  defp to_atom_safe(v), do: v

  defp sanitize_measurements(m) when is_map(m), do: m
  defp sanitize_measurements(_), do: %{}

  # Metadata can contain things that are not JSON-serializable (pids, structs,
  # conns, Ecto queries). We keep scalar fields and inspect non-serializable ones.
  defp sanitize_metadata(m) when is_map(m) do
    Enum.into(m, %{}, fn {k, v} -> {k, sanitize_value(v)} end)
  end

  defp sanitize_metadata(_), do: %{}

  defp sanitize_value(v) when is_binary(v), do: RingBuffer.detach(v)

  defp sanitize_value(v)
       when is_integer(v) or is_float(v) or is_boolean(v) or is_nil(v),
       do: v

  defp sanitize_value(v) when is_atom(v), do: v

  defp sanitize_value(v) when is_list(v) do
    Enum.map(v, &sanitize_value/1)
  end

  defp sanitize_value(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp sanitize_value(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp sanitize_value(%Date{} = d), do: Date.to_iso8601(d)

  defp sanitize_value(v) when is_map(v) do
    cond do
      match?(%{__struct__: _}, v) ->
        inspect(v, limit: 50, printable_limit: 200)

      true ->
        Enum.into(v, %{}, fn {k, val} -> {k, sanitize_value(val)} end)
    end
  end

  defp sanitize_value(v) when is_tuple(v) do
    v |> Tuple.to_list() |> Enum.map(&sanitize_value/1)
  end

  defp sanitize_value(v) when is_pid(v), do: inspect(v)
  defp sanitize_value(v) when is_reference(v), do: inspect(v)
  defp sanitize_value(v) when is_port(v), do: inspect(v)
  defp sanitize_value(v) when is_function(v), do: inspect(v)
  defp sanitize_value(v), do: inspect(v, limit: 50, printable_limit: 200)

  defp normalize_filter(nil), do: nil
  defp normalize_filter([]), do: nil

  defp normalize_filter(filter) when is_list(filter) do
    Enum.map(filter, &to_atom_safe/1)
  end

  defp normalize_filter(filter) when is_binary(filter) do
    filter
    |> String.split([".", "/", " "], trim: true)
    |> Enum.map(&to_atom_safe/1)
  end

  defp normalize_filter(filter) when is_atom(filter), do: [filter]

  defp filter_by_event(events, nil), do: events

  defp filter_by_event(events, prefix) when is_list(prefix) do
    Enum.filter(events, fn e ->
      starts_with?(e.name, prefix)
    end)
  end

  defp starts_with?(_name, []), do: true
  defp starts_with?([], _prefix), do: false

  defp starts_with?([h | rest_name], [h | rest_prefix]),
    do: starts_with?(rest_name, rest_prefix)

  defp starts_with?(_, _), do: false

  defp slow_event(e) do
    cond do
      ecto_query_event?(e.name) ->
        duration = total_duration_native(e.measurements)
        if duration >= ms_to_native(100), do: [{:slow_queries, duration}], else: []

      http_event?(e.name) ->
        duration = native_duration(e.measurements)
        if duration >= ms_to_native(500), do: [{:slow_requests, duration}], else: []

      true ->
        []
    end
  end

  defp ecto_query_event?(name) when is_list(name) do
    match?([:ecto | _], name) and :query in name
  end

  defp ecto_query_event?(_), do: false

  defp http_event?(name) when is_list(name) do
    case name do
      [:phoenix, :endpoint, :stop] -> true
      [:phoenix, :controller, :dispatch, :stop] -> true
      [:phoenix, :router_dispatch, :stop] -> true
      _ -> false
    end
  end

  defp http_event?(_), do: false

  defp total_duration_native(m) do
    case TelemetryOperations.query_time(m) do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp native_duration(m) when is_map(m) do
    case Map.get(m, :duration) do
      v when is_integer(v) -> v
      _ -> 0
    end
  end

  defp native_duration(_), do: 0

  defp ms_to_native(ms) when is_integer(ms) or is_float(ms) do
    try do
      System.convert_time_unit(trunc(ms), :millisecond, :native)
    rescue
      _ -> trunc(ms) * 1_000_000
    end
  end
end
