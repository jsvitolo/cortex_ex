defmodule CortexEx.Diagnostics.CrashDump do
  @moduledoc false
  alias CortexEx.Diagnostics.CrashDump.Parser

  @bytes 64 * 1024 * 1024
  @time_ms 2000
  @chunk 16_384
  @line 1024

  def read(path, max_bytes \\ @bytes, time_ms \\ @time_ms) do
    caller = self()
    tag = make_ref()

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          Process.flag(:sensitive, true)

          result =
            try do
              open(path, min(max_bytes, @bytes), now() + min(time_ms, @time_ms))
            catch
              _, _ -> {:error, :unavailable}
            end

          send(caller, {tag, result})
        end,
        [:monitor, {:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false}}]
      )

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, _} ->
        {:error, :unavailable}
    after
      @time_ms + 500 ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  defp open(path, limit, deadline) do
    with :absolute <- Path.type(path),
         true <- safe_path?(Path.split(path)),
         {:ok, %File.Stat{type: :regular, size: size, inode: inode, major_device: device}} <-
           File.lstat(path),
         {:ok, file} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        # Recheck the opened descriptor before reading any bytes.
        with {:ok, info} <- :file.read_file_info(file),
             %File.Stat{type: :regular, inode: ^inode, major_device: ^device} <-
               File.Stat.from_record(info) do
          scan(
            file,
            min(size, limit),
            deadline,
            0,
            if(size > limit, do: :byte_limit, else: :eof),
            "",
            Parser.new()
          )
        else
          _ -> {:error, :unavailable}
        end
      after
        :file.close(file)
      end
    else
      _ -> {:error, :unavailable}
    end
  end

  defp safe_path?([root | parts]) do
    Enum.reduce_while(parts, root, fn part, dir ->
      path = Path.join(dir, part)

      if part in [".", ".."] or match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path)),
        do: {:halt, false},
        else: {:cont, path}
    end) != false
  end

  defp scan(file, limit, deadline, bytes, stop, carry, state) do
    cond do
      state.stop ->
        Parser.finish(state, bytes, state.stop)

      bytes >= limit ->
        state =
          if stop == :eof and is_binary(carry) and carry != "",
            do: Parser.line(state, carry),
            else: state

        Parser.finish(state, bytes, state.stop || stop)

      now() >= deadline ->
        Parser.finish(state, bytes, :time_limit)

      true ->
        case :file.read(file, min(@chunk, limit - bytes)) do
          {:ok, data} ->
            {carry, state} = lines(data, carry, state)
            scan(file, limit, deadline, bytes + byte_size(data), stop, carry, state)

          :eof ->
            Parser.finish(state, bytes, :eof)

          _ ->
            {:error, :unavailable}
        end
    end
  end

  # nil carry discards an oversized line through its next newline, even if
  # a binary or heap entry spans thousands of chunks.
  defp lines(_, carry, %{stop: stop} = state) when not is_nil(stop), do: {carry, state}

  defp lines(data, carry, state) do
    case :binary.split(data, "\n") do
      [part, rest] ->
        {line, state} = append(carry, part, state)
        state = if line, do: Parser.line(state, line), else: state
        lines(rest, "", state)

      [part] ->
        append(carry, part, state)
    end
  end

  defp append(nil, _, state), do: {nil, state}

  defp append(carry, part, state) when byte_size(carry) + byte_size(part) <= @line,
    do: {carry <> part, state}

  defp append(carry, part, state) do
    # Do not interpret the next section as fields of the previous one.
    prefix = if carry == "", do: part, else: carry

    state =
      cond do
        state.section == :start -> %{state | stop: :invalid}
        match?("=" <> _, prefix) -> Parser.line(state, "=skip")
        true -> state
      end

    {nil, %{state | skipped: state.skipped + 1}}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
