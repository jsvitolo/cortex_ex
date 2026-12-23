defmodule CortexEx.Diagnostics.Cluster do
  @moduledoc false
  alias CortexEx.Diagnostics
  alias CortexEx.MCP.Tools.Diagnose

  def sample(action, names) do
    at = System.system_time(:millisecond)
    vm = Diagnostics.vm_metrics(:erlang.memory() |> Map.new())
    pids = Diagnostics.sample_processes(Process.list())

    queues =
      for pid <- pids, {:message_queue_len, n} <- [Process.info(pid, :message_queue_len)], do: n

    peers = links(names)

    base = %{
      status: :ok,
      sampled_at_ms: at,
      versions: %{
        otp: System.otp_release(),
        elixir: System.version(),
        cortex_ex: to_string(Application.spec(:cortex_ex, :vsn))
      },
      metrics: %{
        memory_bytes: vm.memory_bytes.total,
        processes: vm.limits.process_count.used,
        schedulers_online: vm.schedulers_online,
        run_queue: vm.run_queue,
        queue_per_scheduler: Float.round(vm.run_queue / vm.schedulers_online, 3),
        max_mailbox: Enum.max(queues, fn -> 0 end),
        sampled_processes: length(queues)
      },
      links: peers,
      history: history()
    }

    if action == "diagnose", do: Map.put(base, :diagnose, diagnose()), else: base
  end

  @doc false
  def links(names) do
    connected = Map.new(Node.list(), &{Atom.to_string(&1), &1})

    allowed = CortexEx.Cluster.names()

    for name <- names,
        name != Atom.to_string(node()),
        name in allowed,
        into: %{} do
      {name, link(connected[name])}
    end
  end

  defp link(nil), do: %{connected: false}

  defp link(peer) do
    # OTP TCP distribution uses recv_cnt/send_cnt here, not byte totals.
    case :net_kernel.node_info(peer) do
      {:ok, info} ->
        if info[:state] == :up,
          do: %{connected: true, in_count: info[:in], out_count: info[:out]},
          else: %{connected: :unknown}

      _ ->
        %{connected: :unknown}
    end
  catch
    _, _ -> %{connected: :unknown}
  end

  defp history do
    GenServer.call(CortexEx.Recorder, :cluster_history, 100)
  catch
    :exit, _ -> %{status: :unavailable}
  end

  defp diagnose do
    with {:ok, json} <- Diagnose.diagnose(%{"quick" => true, "limit" => 10}),
         {:ok, report} <- Jason.decode(json) do
      report
      |> Map.take(~w(status cache finding_count))
      |> Map.put("findings", Enum.map(report["findings"], &Map.take(&1, ~w(type severity))))
    else
      _ -> %{status: :unavailable}
    end
  end

  def summarize(rows, action) do
    ok = Enum.filter(rows, &(&1.status == :ok))
    times = Enum.map(ok, & &1.sampled_at_ms)
    spread = if times != [], do: Enum.max(times) - Enum.min(times)

    partial =
      Enum.any?(rows, fn row ->
        row.status != :ok or
          get_in(row, [:diagnose, :status]) == :unavailable or
          get_in(row, [:history, :status]) == :unavailable or
          Enum.any?(row.links, fn {_, link} -> link.connected == :unknown end)
      end)

    base = %{
      action: action,
      nodes: rows,
      partial: partial,
      sample_spread_ms: spread,
      asymmetric_links: asymmetric(ok),
      version_differences:
        for(
          key <- [:otp, :elixir, :cortex_ex],
          length(Enum.uniq_by(ok, & &1.versions[key])) > 1,
          do: key
        )
    }

    if action == "snapshot" or length(ok) < 2 do
      base
    else
      ranges =
        for key <- [:memory_bytes, :processes, :run_queue, :queue_per_scheduler, :max_mailbox],
            into: %{} do
          {low, high} = Enum.min_max_by(ok, & &1.metrics[key])

          {key,
           %{
             min: low.metrics[key],
             max: high.metrics[key],
             highest_nodes: for(row <- ok, row.metrics[key] == high.metrics[key], do: row.node)
           }}
        end

      Map.put(base, :comparison, ranges)
    end
  end

  # Both observations must be present. An unreported link is not a negative vote.
  defp asymmetric(rows) do
    for a <- rows,
        b <- rows,
        a.node < b.node,
        %{connected: left} <- [a.links[b.node]],
        %{connected: right} <- [b.links[a.node]],
        is_boolean(left) and is_boolean(right) and left != right do
      %{
        connected_from: if(left, do: a.node, else: b.node),
        missing_from: if(left, do: b.node, else: a.node)
      }
    end
  end
end
