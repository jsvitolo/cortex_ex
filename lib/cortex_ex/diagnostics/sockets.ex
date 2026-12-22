defmodule CortexEx.Diagnostics.Sockets do
  @moduledoc false
  @limit 32
  @compile {:no_warn_undefined, [:gen_tcp_socket, :gen_udp_socket, :socket]}

  def run(mode, window, id) do
    {targets, omitted, unavailable} = inventory(mode, id)

    if id && targets == [] do
      {:error, "Local port or socket unavailable"}
    else
      first = sample(targets)

      {last, rows} =
        if window > 0 do
          Process.sleep(window)
          last = sample(targets)

          rows =
            for {key, _} <- targets,
                row = last[key] || first[key],
                do: compare(first[key], last[key], row)

          {last, rows}
        else
          {first, Map.values(first)}
        end

      rows = Enum.sort_by(rows, &{&1.queue_bytes || 0, &1.output_bytes || 0}, :desc)

      owners =
        rows
        |> Enum.group_by(& &1.owner)
        |> Enum.map(fn {pid, group} ->
          %{owner: pid, counts: Enum.frequencies_by(group, & &1.kind)}
        end)

      failed =
        for {key, _} <- targets,
            not Map.has_key?(first, key) or not Map.has_key?(last, key),
            do: key

      {:ok,
       %{
         window_ms: window,
         owners: owners,
         entries: Enum.map(rows, &Map.delete(&1, :at)),
         coverage: %{
           partial: failed != [] or unavailable != [] or omitted > 0,
           omitted: omitted,
           unavailable: failed,
           unsupported: unavailable
         }
       }}
    end
  end

  # An exact ID can select a handle beyond the default sample.
  defp inventory(mode, id) do
    {ports, count} =
      if is_nil(id) or String.starts_with?(id, "#Port<") do
        Port.list()
        |> Enum.reduce({[], 0}, fn port, {rows, n} = acc ->
          with true <- is_nil(id) or inspect(port) == id,
               kind when not is_nil(kind) <- kind(port),
               true <- mode == :port_info or kind in [:tcp, :udp] do
            if n < @limit,
              do: {[{inspect(port), {port, kind}} | rows], n + 1},
              else: {rows, n + 1}
          else
            _ -> acc
          end
        end)
      else
        {[], 0}
      end

    {native, unsupported} =
      if id && String.starts_with?(id, "#Port<"), do: {[], []}, else: native_inventory(id)

    # Reserve room for both backends when their inventories exceed the sample.
    native_slots = max(div(@limit, 2), @limit - count)
    selected = Enum.take(native, native_slots)
    rows = Enum.take(Enum.reverse(ports), @limit - length(selected)) ++ selected
    {rows, count + length(native) - length(rows), unsupported}
  end

  defp native_inventory(id) do
    # OTP's gen_tcp/gen_udp wrappers carry the application owner. Prefer
    # them to the underlying native socket and never count both.
    modules = [{:gen_tcp_socket, :tcp}, {:gen_udp_socket, :udp}]

    {wrapped, unsupported} =
      Enum.reduce(modules, {%{}, []}, fn {mod, kind}, {acc, errors} ->
        try do
          sockets =
            for {:"$inet", _, {_, raw}} = handle <- mod.which_sockets(),
                into: acc,
                do: {raw, {handle, kind}}

          {sockets, errors}
        catch
          _, _ -> {acc, [mod | errors]}
        end
      end)

    raw =
      for kind <- [:tcp, :udp],
          sock <- :socket.which_sockets(kind),
          not Map.has_key?(wrapped, sock),
          do: {sock, {sock, kind}}

    entries =
      for {sock, item} <- Map.to_list(wrapped) ++ raw,
          key = to_string(:socket.to_list(sock)),
          is_nil(id) or key == id,
          do: {key, item}

    {entries, unsupported}
  catch
    _, _ -> {[], [:socket]}
  end

  defp kind(port) do
    case Port.info(port, :name) do
      {:name, ~c"tcp_inet"} -> :tcp
      {:name, ~c"udp_inet"} -> :udp
      nil -> nil
      _ -> if is_integer(port_value(port, :os_pid)), do: :external, else: :driver
    end
  end

  defp sample(entries) do
    entries
    |> Task.async_stream(
      fn {key, {handle, kind}} ->
        try do
          row = read(handle, kind)
          {key, Map.merge(row, %{port: key, kind: kind, at: System.monotonic_time(:millisecond)})}
        catch
          _, _ -> nil
        end
      end,
      max_concurrency: 8,
      timeout: 75,
      on_timeout: :kill_task
    )
    |> Enum.reduce(%{}, fn
      {:ok, {key, row}}, acc -> Map.put(acc, key, row)
      _, acc -> acc
    end)
  end

  defp port_value(port, key) do
    case Port.info(port, key) do
      {^key, value} -> value
      nil -> nil
    end
  end

  def volume(port) do
    with input when is_integer(input) <- port_value(port, :input),
         output when is_integer(output) <- port_value(port, :output) do
      {input, output}
    else
      _ -> nil
    end
  end

  defp read(port, kind) when is_port(port) and kind not in [:tcp, :udp] do
    {input, output} = volume(port)
    owner = port_value(port, :connected)
    true = is_pid(owner)

    %{
      backend: :port,
      owner: inspect(owner),
      owner_mailbox: mailbox(owner),
      input_bytes: input,
      output_bytes: output,
      queue_bytes: port_value(port, :queue_size),
      memory_bytes: port_value(port, :memory)
    }
  end

  defp read({:"$socket", _} = raw, kind) do
    %{owner: owner, counters: c} = info = :socket.info(raw)

    opts =
      [{:socket, :sndbuf}, {:socket, :rcvbuf}] ++
        if(kind == :tcp, do: [{:tcp, :nodelay}], else: [])

    options =
      for {level, key} <- opts,
          {:ok, v} <- [:socket.getopt(raw, level, key)],
          into: %{},
          do: {key, v}

    %{
      backend: :native,
      owner: inspect(owner),
      owner_mailbox: mailbox(owner),
      input_bytes: c.read_byte,
      output_bytes: c.write_byte,
      sends: c.write_pkg,
      queue_bytes: nil,
      write_waits: c.write_waits,
      writers: info.num_writers,
      options: options
    }
  end

  defp read(handle, kind) do
    %{owner: owner, counters: c} = :inet.info(handle)
    true = is_pid(owner)
    opts = [:active, :sndbuf, :recbuf, :buffer] ++ if(kind == :tcp, do: [:nodelay], else: [])

    options =
      case :inet.getopts(handle, opts) do
        {:ok, values} -> Map.new(values)
        _ -> %{}
      end

    base = %{
      owner: inspect(owner),
      owner_mailbox: mailbox(owner),
      options: options,
      input_bytes: c.recv_oct,
      output_bytes: c.send_oct,
      sends: c.send_cnt
    }

    case handle do
      port when is_port(port) ->
        Map.merge(base, %{backend: :inet, queue_bytes: c.send_pend})

      {:"$inet", _, {_, raw}} ->
        info = :socket.info(raw)

        Map.merge(base, %{
          backend: :socket,
          queue_bytes: nil,
          write_waits: info.counters.write_waits,
          writers: info.num_writers
        })
    end
  end

  defp mailbox(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} -> n
      _ -> nil
    end
  end

  defp compare(nil, _, row), do: Map.put(row, :status, :missing_initial)
  defp compare(_, nil, row), do: Map.put(row, :status, :closed_or_unavailable)

  defp compare(a, b, _) do
    delta =
      for key <- [:input_bytes, :output_bytes, :sends, :write_waits],
          is_integer(a[key]) and is_integer(b[key]) and b[key] >= a[key],
          into: %{},
          do: {key, b[key] - a[key]}

    mean =
      if is_integer(delta[:sends]) and delta.sends > 0 and is_integer(delta[:output_bytes]),
        do: Float.round(delta.output_bytes / delta.sends, 1)

    active_backlog =
      a.owner == b.owner and b.options[:active] == true and is_integer(a.owner_mailbox) and
        is_integer(b.owner_mailbox) and b.owner_mailbox >= 100 and
        b.owner_mailbox > a.owner_mailbox and (delta[:input_bytes] || 0) > 0

    signals =
      for {true, label} <- [
            {(a.queue_bytes || 0) > 0 and (b.queue_bytes || 0) > 0, :queued_at_both_samples},
            {(b.queue_bytes || 0) > (a.queue_bytes || 0), :send_queue_grew},
            {(delta[:write_waits] || 0) > 0, :write_waits},
            {is_integer(b.options[:sndbuf]) and is_integer(b.queue_bytes) and
               b.queue_bytes > b.options.sndbuf, :queue_above_send_buffer},
            {b.options[:nodelay] == false and is_number(mean) and mean <= 256 and
               delta.sends >= 10, :small_writes_with_nagle},
            {active_backlog, :active_owner_backlog},
            {a.owner != b.owner, :owner_changed}
          ],
          do: label

    Map.merge(b, %{
      elapsed_ms: b.at - a.at,
      delta: delta,
      signals: signals,
      initial_queue_bytes: a.queue_bytes,
      initial_owner_mailbox: a.owner_mailbox,
      mean_send_bytes: mean,
      status: :ok
    })
  end
end
