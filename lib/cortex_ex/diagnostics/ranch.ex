defmodule CortexEx.Diagnostics.Ranch do
  @moduledoc false
  alias CortexEx.{CowboyStream, Diagnostics}
  alias CortexEx.Diagnostics.HTTPServer
  @compile {:no_warn_undefined, [:ranch, :ranch_server, :ranch_conns_sup]}
  @listeners 16
  @supervisors 256

  def snapshot(adapter \\ :ranch) do
    versions =
      Map.new([:ranch, :cowboy], fn app ->
        {app, if(v = Application.spec(app, :vsn), do: to_string(v))}
      end)

    result =
      cond do
        is_nil(versions.ranch) or is_nil(versions[adapter]) or
            is_nil(Process.whereis(:ranch_server)) ->
          %{status: :unavailable}

        not String.starts_with?(versions.ranch, "2.") or
            not String.starts_with?(versions[adapter], "2.") ->
          %{status: :unsupported}

        true ->
          HTTPServer.bounded(fn -> discover(adapter) end)
      end

    Map.merge(%{versions: versions, listeners: []}, result)
  end

  defp discover(adapter) do
    refs = :ranch_server.get_listener_sups()

    listeners =
      for {ref, _} <- Enum.take(refs, @listeners),
          row = listener(ref),
          adapter == :ranch or row.adapter == :cowboy,
          do: row

    status =
      cond do
        length(refs) > @listeners or
            Enum.any?(listeners, &(&1.status not in [:running, :suspended])) ->
          :partial

        listeners == [] ->
          :no_listener

        true ->
          :ok
      end

    %{status: status, listeners: listeners}
  end

  defp listener(ref) do
    # Startup arguments may contain TLS keys, routing tables and credentials.
    # Only extract the protocol inside the bounded collector.
    [_, _, _, protocol, _] = :ranch_server.get_listener_start_args(ref)
    adapter = if protocol in [:cowboy_clear, :cowboy_tls], do: :cowboy, else: :ranch
    port = :ranch.get_port(ref)
    measure(ref, %{adapter: adapter, port: if(is_integer(port), do: port)})
  catch
    _, _ -> %{status: :unavailable, adapter: :unknown}
  end

  defp measure(ref, base) do
    sups = :ranch_server.get_connections_sups(ref)

    if length(sups) in 1..@supervisors do
      limit = :ranch.get_max_connections(ref)
      status = :ranch.get_status(ref)
      acceptors = if status == :running, do: length(:ranch.procs(ref, :acceptors)), else: 0
      counts = for {_, pid} <- sups, do: :ranch_conns_sup.active_connections(pid)
      total = Enum.sum(for {_, pid} <- sups, do: Supervisor.count_children(pid).active)
      full = Enum.count(counts, &(is_integer(limit) and &1 >= limit))
      capacity = if is_integer(limit), do: limit * length(counts), else: :infinity

      Map.merge(base, %{
        status: status,
        acceptors: acceptors,
        supervisors: length(counts),
        max_connections_per_supervisor: limit,
        capacity: capacity,
        active_connections: Enum.sum(counts),
        all_connections: total,
        peak_supervisor_connections: Enum.max(counts),
        full_supervisors: full,
        saturated: full == length(counts),
        streams: streams(base.adapter, ref, total)
      })
    else
      Map.put(base, :status, :unsupported)
    end
  catch
    _, _ -> Map.put(base, :status, :unavailable)
  end

  defp streams(:ranch, _, _), do: %{status: :not_applicable}

  defp streams(:cowboy, ref, total) do
    with %{stream_handlers: [CowboyStream | _]} <- :ranch.get_protocol_options(ref),
         {requests, busy} when busy <= total <- CowboyStream.counts(ref) do
      %{
        status: :observed,
        in_flight: requests,
        busy_connections: busy,
        estimated_idle_connections: total - busy
      }
    else
      _ -> %{status: :unavailable}
    end
  end

  def findings(snapshot) do
    for %{status: :running, full_supervisors: n} = row <- snapshot.listeners, n > 0 do
      Diagnostics.finding(
        :http_capacity,
        row.saturated,
        Map.take(row, [
          :adapter,
          :port,
          :active_connections,
          :capacity,
          :full_supervisors,
          :supervisors,
          :acceptors
        ]),
        "Inspect Ranch supervisor limits and Cowboy streams before increasing connection capacity.",
        n
      )
    end
  end
end
