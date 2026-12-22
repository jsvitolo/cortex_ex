defmodule CortexEx.Diagnostics.HTTPServer do
  @moduledoc false
  alias CortexEx.Diagnostics

  @max_processes 20_000
  @max_acceptors 256
  @sample 256
  @timeout 50

  def snapshot do
    versions =
      Map.new([:thousand_island, :bandit, :phoenix], fn app ->
        {app, if(v = Application.spec(app, :vsn), do: to_string(v))}
      end)

    result =
      cond do
        is_nil(versions.thousand_island) ->
          %{status: :unavailable}

        not String.starts_with?(versions.thousand_island, "1.") or
            String.to_integer(System.otp_release()) < 26 ->
          %{status: :unsupported}

        true ->
          bounded(&discover/0)
      end

    Map.merge(%{versions: versions, listeners: []}, result)
  end

  # Supervisor state can contain startup arguments. Only copy it inside a
  # short-lived process and only return aggregate counts.
  def bounded(fun) do
    parent = self()
    tag = make_ref()

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          result =
            try do
              fun.()
            catch
              _, _ -> %{status: :unsupported}
            end

          send(parent, {tag, result})
        end,
        [:monitor, {:max_heap_size, %{size: 750_000, kill: true, error_logger: false}}]
      )

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, _, _, _} ->
        %{status: :interrupted}
    after
      250 ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        %{status: :timeout}
    end
  end

  defp discover do
    pids = Process.list()

    servers =
      for pid <- Enum.take(pids, @max_processes),
          match?(
            {_, {:supervisor, ThousandIsland.Server, _}},
            Process.info(pid, {:dictionary, :"$initial_call"})
          ),
          do: pid

    listeners = Enum.map(Enum.take(servers, 8), &listener/1)

    status =
      cond do
        length(pids) > @max_processes or length(servers) > 8 or
            Enum.any?(listeners, &(&1.status != :ok)) ->
          :partial

        listeners == [] ->
          :no_listener

        true ->
          :ok
      end

    %{status: status, listeners: listeners}
  end

  defp children(pid), do: GenServer.call(pid, :which_children, @timeout)

  defp child(list, id) do
    {^id, pid, _, _} = List.keyfind(list, id, 0)
    pid
  end

  defp listener(pid) do
    tree = children(pid)
    pool = child(tree, :acceptor_pool_supervisor)
    groups = children(pool)
    listener = child(tree, :listener)

    port =
      if is_pid(listener) do
        case GenServer.call(listener, :listener_info, @timeout) do
          {_, p} when is_integer(p) -> p
          _ -> nil
        end
      end

    adapter =
      case Process.info(pid, {:dictionary, :"$process_label"}) do
        {_, {:thousand_island, :server, {_, Bandit.DelegatingHandler}}} -> :bandit
        _ -> :thousand_island
      end

    base = %{pid: inspect(pid), adapter: adapter, port: port, partitions: length(groups)}

    cond do
      not is_pid(listener) -> Map.put(base, :status, :suspended)
      length(groups) not in 1..@max_acceptors -> Map.put(base, :status, :unsupported)
      true -> Map.merge(base, measure(groups))
    end
  catch
    _, _ -> %{pid: inspect(pid), status: :unavailable}
  end

  defp measure(groups) do
    parts =
      for {_, sup, _, _} <- groups do
        tree = children(sup)
        conn = child(tree, :connection_sup)
        count = GenServer.call(conn, :count_children, @timeout)[:active]
        {count, conn, acceptor(child(tree, :acceptor))}
      end

    # Thousand Island 1.x uses the same num_connections for every partition.
    # Read max_children once, from the smallest supervisor.
    {smallest, sup, _} = Enum.min_by(parts, &elem(&1, 0))

    limit =
      if smallest <= 1000 do
        case :sys.get_state(sup, @timeout) do
          %DynamicSupervisor{max_children: n} -> n
          _ -> nil
        end
      end

    capacity = if is_integer(limit), do: limit * length(parts), else: limit
    total = Enum.sum(for {n, _, _} <- parts, do: n)
    full = if is_integer(limit), do: Enum.count(parts, fn {n, _, _} -> n >= limit end)

    states =
      parts
      |> Stream.filter(fn {n, _, _} -> n in 1..1000 end)
      |> Stream.flat_map(fn {_, conn, _} -> children(conn) end)
      |> Enum.take(@sample)
      |> Enum.frequencies_by(fn {_, pid, _, _} -> connection(pid) end)

    %{
      status: :ok,
      capacity: capacity,
      connections: total,
      full_partitions: full,
      utilization_pct:
        if(is_integer(capacity) and capacity > 0, do: Float.round(total * 100 / capacity, 1)),
      acceptors: Enum.frequencies_by(parts, &elem(&1, 2)),
      sampled_connections: states,
      sampled: Enum.sum(Map.values(states))
    }
  end

  defp acceptor(pid) when is_pid(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        cond do
          Enum.any?(
            stack,
            &match?({ThousandIsland.Connection, :start_child_with_retry, _, _}, &1)
          ) ->
            :capacity_wait

          Enum.any?(stack, fn {_, f, _, _} -> f in [:accept, :accept0] end) and
              not Enum.any?(stack, &match?({Process, :sleep, _, _}, &1)) ->
            :accepting

          true ->
            :other
        end

      _ ->
        :unavailable
    end
  end

  defp acceptor(_), do: :unavailable

  defp connection(pid) when is_pid(pid) do
    case Process.info(pid, [:status, :current_function]) do
      [status: :waiting, current_function: {m, f, _}]
      when {m, f} in [{:gen_server, :loop}, {:prim_inet, :recv0}, {:prim_inet, :recv}] ->
        :idle

      [status: s, current_function: _] when s in [:waiting, :running, :runnable] ->
        :busy

      _ ->
        :unknown
    end
  end

  defp connection(_), do: :unknown

  def findings(snapshot) do
    for %{full_partitions: n} = listener <- snapshot.listeners, is_integer(n) and n > 0 do
      Diagnostics.finding(
        :http_capacity,
        listener.connections >= listener.capacity,
        Map.take(listener, [:pid, :port, :connections, :capacity, :full_partitions, :acceptors]),
        "Check bandit for idle sockets and slow endpoints. Use bandit_watch during traffic to confirm failed admissions.",
        n
      )
    end
  end
end
