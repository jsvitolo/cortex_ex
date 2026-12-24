defmodule CortexEx.Diagnostics.LiveView do
  @moduledoc false
  alias CortexEx.{Diagnostics, TelemetryTracker, TelemetryOperations}
  alias CortexEx.MCP.Tools.Runtime
  alias CortexEx.Diagnostics.LiveView.AssignSizes

  # Phoenix replaces the channel initial call when the view mounts.
  def identity(pid) when node(pid) == node() do
    case dictionary(pid, :"$initial_call") do
      {Phoenix.LiveView.Channel, :init, _} ->
        {Phoenix.LiveView.Channel, nil}

      {view, :mount, 3} when is_atom(view) and not is_nil(view) ->
        transport = dictionary(pid, :"$phx_transport_pid")

        if is_pid(transport) or
             match?({Phoenix.LiveView, ^view, _}, dictionary(pid, :"$process_label")),
           do: {view, if(is_pid(transport), do: transport)}

      _ ->
        nil
    end
  end

  def identity(_), do: nil

  defp dictionary(pid, key) do
    case Process.info(pid, {:dictionary, key}) do
      {_, value} -> value
      _ -> nil
    end
  rescue
    ArgumentError ->
      with {:dictionary, dict} <- Process.info(pid, :dictionary), do: Keyword.get(dict, key)
  end

  def run(args) when is_map(args) do
    seconds = Map.get(args, "window_seconds", 60)
    limit = Map.get(args, "limit", 10)
    sizes = Map.get(args, "assign_sizes", false)
    interval = args["compare_ms"]

    with true <- Map.keys(args) -- ~w(pid limit window_seconds assign_sizes compare_ms) == [],
         true <- seconds in 1..3600 and limit in 1..50 and is_boolean(sizes),
         true <- not Map.has_key?(args, "compare_ms") or (sizes and interval in 50..1000),
         {:ok, pid} <- target(args),
         true <- not sizes or is_pid(pid),
         {:ok, assigns} <-
           if(sizes, do: AssignSizes.measure(pid, interval, limit), else: {:ok, nil}) do
      result = report(pid, seconds, limit)
      Jason.encode(if sizes, do: Map.put(result, :assign_sizes, assigns), else: result)
    else
      false ->
        {:error,
         "Invalid LiveView options. assign_sizes requires a PID and compare_ms requires assign_sizes."}

      error ->
        error
    end
  end

  def run(_), do: {:error, "Expected an object"}

  defp target(%{"pid" => value}) do
    with {:ok, pid} <- Runtime.live_local_pid(value) do
      if identity(pid), do: {:ok, pid}, else: {:error, "Expected a LiveView process"}
    end
  end

  defp target(_), do: {:ok, nil}

  defp report(pid, seconds, limit) do
    {events, capped, attached} = sample(seconds)
    target = if pid, do: inspect(pid)
    events = if target, do: Enum.filter(events, &(&1.pid == target)), else: events
    history = Enum.group_by(events, &{&1.view, &1.pid})
    all = if pid, do: [pid], else: Process.list()
    scanned = Diagnostics.sample_processes(all)

    rows =
      for p <- scanned,
          {view, _} <- [identity(p)],
          info = Process.info(p, [:memory, :message_queue_len]) do
        id = inspect(p)
        samples = Map.get(history, {view, id}, [])

        delta =
          case samples do
            [last, _ | _] -> last.memory_bytes - List.last(samples).memory_bytes
            _ -> nil
          end

        %{
          pid: id,
          view: inspect(view),
          memory_bytes: info[:memory],
          message_queue_len: info[:message_queue_len],
          callback_samples: length(samples),
          memory_delta_bytes: delta
        }
      end

    views =
      rows
      |> Enum.group_by(& &1.view)
      |> Enum.map(fn {view, group} ->
        %{
          view: view,
          count: length(group),
          memory_bytes: Enum.sum(Enum.map(group, & &1.memory_bytes)),
          growing: Enum.count(group, &((&1.memory_delta_bytes || 0) > 0))
        }
      end)
      |> Enum.sort_by(& &1.memory_bytes, :desc)

    callbacks =
      events
      |> Enum.group_by(&{&1.view, &1.callback})
      |> Enum.map(fn {{view, callback}, group} ->
        stats =
          TelemetryOperations.stats(for e <- group, do: {callback, e.duration, false})

        stats |> Map.delete(:errors) |> Map.merge(%{view: inspect(view), callback: callback})
      end)
      |> Enum.sort_by(& &1.p95_ms, :desc)

    ranked = Enum.sort_by(rows, &{&1.memory_delta_bytes || 0, &1.memory_bytes}, :desc)

    %{
      window_seconds: seconds,
      coverage: %{
        scanned: length(scanned),
        truncated: length(scanned) < length(all),
        matched: length(rows),
        views: length(views),
        callback_groups: length(callbacks),
        buffer_capped: capped,
        telemetry_attached: attached
      },
      views: Enum.take(views, limit),
      processes: Enum.take(ranked, limit),
      callbacks: Enum.take(callbacks, limit)
    }
  end

  defp sample(seconds) do
    GenServer.call(TelemetryTracker, {:live_view_sample, seconds}, 150)
  catch
    :exit, _ -> {[], false, false}
  end
end
