defmodule CortexEx.Diagnostics.CrashDump.Parser do
  @moduledoc false
  # All keys and labels are fixed. Never turn dump text into terms or atoms.
  @memory ~w(total processes processes_used system atom atom_used binary code ets maximum)a
  @fields [
    {:processes, "Memory", :memory_bytes},
    {:processes, "Message queue length", :queue_length},
    {:processes, "Stack+heap", :stack_heap_words},
    {:processes, "Reductions", :reductions},
    {:ets, "Objects", :objects},
    {:ets, "Words", :words},
    {:ports, "Queue", :queue_bytes},
    {:ports, "Input", :input_bytes},
    {:ports, "Output", :output_bytes}
  ]
  @ranks [
    processes: :memory_bytes,
    mailboxes: :queue_length,
    ets: :words,
    ports: :queue_bytes,
    stacks: :frames
  ]
  @pid ~r/\A<[0-9]{1,12}\.[0-9]{1,12}\.[0-9]{1,12}>\z/
  @port ~r/\A#Port<[0-9]{1,12}\.[0-9]{1,12}>\z/

  def new do
    %{
      section: :start,
      stop: nil,
      skipped: 0,
      version: nil,
      cause: :unknown,
      memory: %{},
      counts: %{processes: 0, ets: 0, ports: 0, stacks: 0},
      top: Map.new(@ranks, fn {key, _} -> {key, []} end),
      row: %{}
    }
  end

  def line(state, line) do
    size = byte_size(line) - 1

    case line do
      <<body::binary-size(size), 13>> -> parse(state, body)
      _ -> parse(state, line)
    end
  end

  defp parse(%{section: :start} = s, "=erl_crash_dump:" <> v) do
    if Regex.match?(~r/\A[0-9]{1,2}\.[0-9]{1,2}\z/, v),
      do: %{s | version: :binary.copy(v), section: :header},
      else: %{s | stop: :invalid}
  end

  defp parse(%{section: :start} = s, _), do: %{s | stop: :invalid}
  defp parse(s, "=" <> tag), do: section(flush(s), tag)
  defp parse(%{section: :header} = s, "Slogan: " <> reason), do: %{s | cause: cause(reason)}

  for key <- @memory do
    defp parse(%{section: :memory} = s, unquote(Atom.to_string(key) <> ": ") <> value) do
      %{s | memory: number(s.memory, unquote(key), value)}
    end
  end

  for {section, label, key} <- @fields do
    defp parse(%{section: unquote(section)} = s, unquote(label <> ": ") <> value) do
      %{s | row: number(s.row, unquote(key), value)}
    end
  end

  defp parse(%{section: :stacks, row: row} = s, "0x" <> line) do
    case Regex.run(
           ~r/\A[a-fA-F0-9]+:SReturn addr 0x[a-fA-F0-9]+ \(([^: ]+):[^ )]+\/[0-9]+(?: \+ [0-9]+)?\)\z/,
           line,
           capture: :all_but_first
         ) do
      [module] ->
        categories =
          if row.frames < 8, do: [category(module) | row.categories], else: row.categories

        %{s | row: %{row | frames: row.frames + 1, categories: categories}}

      _ ->
        s
    end
  end

  defp parse(s, _), do: s

  defp category(m) when m in ["gen_server", "gen", "gen_statem", "supervisor", "proc_lib"],
    do: :otp

  defp category(m) when m in ["erts_internal", "erlang", "init", "erl_eval"], do: :runtime
  defp category(m) when m in ["inet", "gen_tcp", "prim_inet", "ssl", "socket"], do: :network
  defp category(m) when m in ["file", "prim_file", "io"], do: :io
  defp category(m) when m in ["ets", "dets", "mnesia"], do: :storage
  defp category(_), do: :other

  defp cause(text) do
    cond do
      Regex.match?(
        ~r/\A(?:[a-zA-Z0-9_]+: )?(?:Cannot allocate|Cannot reallocate|Out of memory|Failed to allocate)/i,
        text
      ) ->
        :allocation_failure

      Regex.match?(~r/\A(?:no more index entries in atom_tab|atom table is full)/i, text) ->
        :atom_limit

      Regex.match?(~r/\A(?:too many processes|process table is full)/i, text) ->
        :process_limit

      Regex.match?(~r/\A(?:too many ports|port table is full)/i, text) ->
        :port_limit

      Regex.match?(
        ~r/\A(?:Kernel pid terminated|init terminating in do_boot|Kernel start failed)/i,
        text
      ) ->
        :runtime_termination

      true ->
        :unclassified
    end
  end

  defp section(s, "end"), do: %{s | stop: :end}
  defp section(s, "abort:" <> _), do: %{s | stop: :aborted}
  defp section(s, "memory"), do: %{s | section: :memory}
  defp section(s, "proc:" <> pid), do: start(s, :processes, pid, @pid)
  defp section(s, "proc_stack:" <> pid), do: start(s, :stacks, pid, @pid)
  defp section(s, "ets:" <> pid), do: start(s, :ets, pid, @pid)
  defp section(s, "port:" <> id), do: start(s, :ports, id, @port)
  defp section(s, _), do: %{s | section: :skip}

  defp start(s, type, id, pattern) do
    if Regex.match?(pattern, id) do
      id = :binary.copy(id)

      row =
        case type do
          :ports -> %{port: id}
          :ets -> %{owner: id, index: s.counts.ets + 1}
          :stacks -> %{pid: id, frames: 0, categories: []}
          :processes -> %{pid: id}
        end

      %{s | section: type, row: row, counts: Map.update!(s.counts, type, &(&1 + 1))}
    else
      %{s | section: :skip}
    end
  end

  defp number(row, key, value) when byte_size(value) in 1..20 do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> Map.put(row, key, n)
      _ -> row
    end
  end

  defp number(row, _, _), do: row

  defp flush(%{section: :processes} = s), do: s |> rank(:processes) |> rank(:mailboxes)

  defp flush(%{section: :stacks, row: row} = s),
    do: rank(%{s | row: %{row | categories: Enum.reverse(row.categories)}}, :stacks)

  defp flush(%{section: section} = s) when section in [:ports, :ets], do: rank(s, section)
  defp flush(s), do: s

  defp rank(s, type) do
    key = @ranks[type]
    rows = s.top[type]

    if is_integer(s.row[key]) and (length(rows) < 5 or s.row[key] > List.last(rows)[key]) do
      top = [s.row | rows] |> Enum.sort_by(& &1[key], :desc) |> Enum.take(5)
      %{s | top: Map.put(s.top, type, top)}
    else
      s
    end
  end

  def finish(%{version: nil}, _, :time_limit), do: {:error, :timeout}
  def finish(%{version: nil}, _, _), do: {:error, :invalid}

  def finish(state, bytes, stop) do
    s = if stop in [:end, :aborted], do: state, else: flush(state)
    missing = for {key, n} <- Map.put(s.counts, :memory, map_size(s.memory)), n == 0, do: key

    hints =
      for {true, hint} <- [
            {s.cause == :allocation_failure, :check_memory_limits_and_allocator_pressure},
            {Enum.any?(s.top.mailboxes, &(&1.queue_length >= 100)), :check_slow_consumers},
            {Enum.any?(s.top.ports, &(&1.queue_bytes > 0)), :check_port_backpressure}
          ],
          do: hint

    {:ok,
     %{
       coverage: %{
         format_version: s.version,
         bytes_read: bytes,
         stop: stop,
         complete: stop == :end,
         missing_sections: missing,
         oversized_lines: s.skipped
       },
       evidence: %{declared_cause: s.cause, memory_bytes: s.memory, counts: s.counts, top: s.top},
       hypotheses: hints
     }}
  end
end
