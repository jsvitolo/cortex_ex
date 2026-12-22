defmodule CortexEx.Cluster do
  @moduledoc false
  use GenServer
  alias CortexEx.Diagnostics.Cluster, as: Report
  alias CortexEx.{Identity, Users}

  @protocol 1
  @concurrency 4

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  @impl true
  def init(_), do: {:ok, %{}}

  def names do
    configured = Application.get_env(:cortex_ex, :cluster_nodes, [])
    peers = for name <- configured, is_binary(name) and byte_size(name) in 1..255, do: name
    Enum.uniq([Atom.to_string(node()) | peers])
  end

  def collect(names, action, timeout, identity) do
    # Only existing, visible connections supply node atoms. Never resolve user input.
    connected = Map.new(Node.list(), &{Atom.to_string(&1), &1})

    email =
      case identity do
        %Identity{email: email} -> email
        _ -> nil
      end

    local = Atom.to_string(node())

    rows =
      names
      |> Task.async_stream(
        fn name ->
          try do
            cond do
              name == local -> Report.sample(action, names)
              is_nil(email) -> %{status: :denied}
              not Map.has_key?(connected, name) -> %{status: :not_connected}
              true -> query(connected[name], names, action, timeout, email)
            end
          catch
            _, _ -> %{status: :unavailable}
          end
        end,
        max_concurrency: @concurrency,
        timeout: timeout,
        on_timeout: :kill_task
      )
      |> Enum.zip(names)
      |> Enum.map(fn
        {{:ok, row}, name} -> Map.put(row, :node, name)
        {{:exit, :timeout}, name} -> %{node: name, status: :timeout}
        {_, name} -> %{node: name, status: :unavailable}
      end)

    Report.summarize(rows, action)
  end

  # A registered receiver keeps the protocol limited to a fixed set of reads.
  # :noconnect also covers disconnects between discovery and the actual send.
  defp query(peer, names, action, timeout, email) do
    ref = make_ref()
    msg = {:sample, @protocol, self(), ref, email, action, names, timeout}

    case send_connected({__MODULE__, peer}, msg) do
      :ok ->
        receive do
          {^ref, @protocol, result} -> result
          {^ref, _, _} -> %{status: :incompatible}
        after
          timeout -> %{status: :timeout}
        end

      :noconnect ->
        %{status: :not_connected}

      :nosuspend ->
        %{status: :busy}
    end
  end

  defp send_connected(to, message), do: :erlang.send(to, message, [:noconnect, :nosuspend])

  @impl true
  def handle_info({:sample, version, from, ref, email, action, names, timeout}, workers)
      when is_pid(from) and is_reference(ref) and is_binary(email) and is_list(names) and
             length(names) in 1..8 and timeout in 100..3000 do
    sender = node(from)

    cond do
      sender not in Node.list() or Atom.to_string(sender) not in names() ->
        reply(from, ref, :denied, workers)

      version != @protocol or action not in ~w(compare snapshot diagnose) ->
        reply(from, ref, :incompatible, workers)

      map_size(workers) >= @concurrency ->
        reply(from, ref, :busy, workers)

      true ->
        {pid, monitor} =
          spawn_monitor(fn ->
            result =
              try do
                case Users.get_permissions(email) do
                  :admin -> Report.sample(action, names)
                  {:member, _} -> Report.sample(action, names)
                  _ -> %{status: :denied}
                end
              catch
                _, _ -> %{status: :unavailable}
              end

            send_connected(from, {ref, @protocol, result})
          end)

        timer = Process.send_after(self(), {:expire, monitor}, timeout)
        {:noreply, Map.put(workers, monitor, {pid, timer})}
    end
  end

  def handle_info({:expire, monitor}, workers) do
    case workers[monitor] do
      {pid, _} -> Process.exit(pid, :kill)
      nil -> :ok
    end

    {:noreply, workers}
  end

  def handle_info({:DOWN, monitor, :process, _, _}, workers) do
    case workers[monitor] do
      {_, timer} -> Process.cancel_timer(timer)
      nil -> :ok
    end

    {:noreply, Map.delete(workers, monitor)}
  end

  def handle_info(_, workers), do: {:noreply, workers}

  defp reply(from, ref, status, workers) do
    send_connected(from, {ref, @protocol, %{status: status}})
    {:noreply, workers}
  end
end
