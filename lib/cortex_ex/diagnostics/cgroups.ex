defmodule CortexEx.Diagnostics.Cgroups do
  @moduledoc false

  # Read only kernel-provided paths. Never use a path from an MCP argument.
  @max_depth 12
  @v1_unlimited 9_223_372_036_854_771_712

  def snapshot do
    case :os.type() do
      {:unix, :linux} -> collect(&read/1)
      _ -> %{status: :unsupported, cpu: nil, memory: nil}
    end
  end

  defp read(path) do
    max_bytes = if path == "/proc/self/mountinfo", do: 256 * 1024, else: 8192

    case File.open(path, [:read, :binary, :raw], fn file -> IO.binread(file, max_bytes + 1) end) do
      {:ok, value} when is_binary(value) and byte_size(value) <= max_bytes -> value
      _ -> nil
    end
  end

  @doc false
  def collect(read) do
    paths = memberships(read.("/proc/self/cgroup"))
    mounts = mounts(read.("/proc/self/mountinfo"))
    cpu = controller("cpu", paths, mounts, read)
    memory = controller("memory", paths, mounts, read)

    status =
      cond do
        is_nil(cpu) and is_nil(memory) ->
          :unavailable

        is_nil(cpu) or is_nil(memory) or cpu.limit == :unknown or memory.limit == :unknown or
          not cpu.complete or not memory.complete or is_nil(memory.used_bytes) or
          is_nil(cpu.periods) or is_nil(cpu.throttled_periods) ->
          :partial

        true ->
          :available
      end

    %{status: status, cpu: cpu, memory: memory}
  rescue
    _ -> %{status: :unavailable, cpu: nil, memory: nil}
  end

  defp memberships(text) do
    for line <- String.split(text || "", "\n"),
        [_, names, "/" <> _ = path] <- [String.split(line, ":", parts: 3)],
        name <- String.split(names, ","),
        into: %{},
        do: {name, path}
  end

  defp mounts(text) do
    for line <- String.split(text || "", "\n"),
        [left, right] <- [String.split(line, " - ", parts: 2)],
        [_, _, _, root, mount | _] <- [String.split(left)],
        [type, _, opts | _] <- [String.split(right)],
        type in ["cgroup", "cgroup2"],
        name <- if(type == "cgroup2", do: [""], else: String.split(opts, ",")),
        name in ["", "cpu", "memory"],
        into: %{},
        do: {name, {root, mount}}
  end

  defp controller(name, paths, mounts, read) do
    key = if Map.has_key?(paths, name), do: name, else: ""
    version = if key == "", do: 2, else: 1

    with {root, "/" <> _ = mount} <- mounts[key],
         "/" <> _ = path <- paths[key],
         false <- ".." in Path.split(path),
         relative when is_binary(relative) <- relative(path, root) do
      parts = String.split(relative, "/", trim: true)
      # Inspect the leaf and visible ancestors. Keep usage and counters at
      # the level imposing the limit, including sibling usage at that level.
      dirs =
        for depth <- 0..min(length(parts), @max_depth),
            do: {Path.join([mount | Enum.take(parts, length(parts) - depth)]), depth}

      levels =
        for {dir, depth} <- dirs do
          {limit(name, version, dir, read), dir, depth}
        end

      {value, dir, depth} =
        Enum.min_by(levels, fn {v, _, _} -> if is_number(v), do: v, else: :infinity end)

      complete = length(parts) <= @max_depth and not Enum.any?(levels, &(elem(&1, 0) == :unknown))
      value = if value == :unlimited and not complete, do: :unknown, else: value

      info = %{
        version: version,
        ancestor_levels: depth,
        complete: complete,
        limit: if(is_number(value), do: :limited, else: value)
      }

      data = details(name, version, dir, read)

      Map.merge(info, data)
      |> Map.put(
        if(name == "cpu", do: :quota_cores, else: :limit_bytes),
        if(is_number(value), do: value)
      )
      |> Map.put(:scope, :erlang.phash2({dir, path, root, version, value}))
    else
      _ -> nil
    end
  end

  # The mount root may be outside the process's cgroup namespace.
  defp relative("/", _), do: ""
  defp relative(path, "/"), do: path

  defp relative(path, root) do
    if path == root or String.starts_with?(path, root <> "/"),
      do: String.replace_prefix(path, root, "")
  end

  defp limit("cpu", 2, dir, read) do
    case String.split(read.(Path.join(dir, "cpu.max")) || "") do
      ["max", period] -> quota(:unlimited, number(period))
      [quota, period] -> quota(number(quota), number(period))
      _ -> :unknown
    end
  end

  defp limit("cpu", 1, dir, read) do
    raw = String.trim(read.(Path.join(dir, "cpu.cfs_quota_us")) || "")
    period = number(read.(Path.join(dir, "cpu.cfs_period_us")))
    quota(if(raw == "-1", do: :unlimited, else: number(raw)), period)
  end

  defp limit("memory", v, dir, read) do
    key = if v == 2, do: "memory.max", else: "memory.limit_in_bytes"
    raw = String.trim(read.(Path.join(dir, key)) || "")

    case number(raw) do
      _ when raw == "max" and v == 2 -> :unlimited
      n when is_integer(n) and v == 1 and n >= @v1_unlimited -> :unlimited
      n when is_integer(n) and n > 0 -> n
      _ -> :unknown
    end
  end

  defp quota(:unlimited, p) when is_integer(p) and p > 0, do: :unlimited
  defp quota(q, p) when is_integer(q) and q > 0 and is_integer(p) and p > 0, do: q / p
  defp quota(_, _), do: :unknown

  defp details("cpu", v, dir, read) do
    stats = stats(read.(Path.join(dir, "cpu.stat")))
    time = if v == 2, do: stats["throttled_usec"], else: stats["throttled_time"]

    %{
      periods: stats["nr_periods"],
      throttled_periods: stats["nr_throttled"],
      throttled_us: if(v == 1 and is_integer(time), do: div(time, 1000), else: time)
    }
  end

  defp details("memory", v, dir, read) do
    {usage, events} =
      if v == 2,
        do: {"memory.current", "memory.events"},
        else: {"memory.usage_in_bytes", "memory.oom_control"}

    %{
      used_bytes: number(read.(Path.join(dir, usage))),
      oom_kills: stats(read.(Path.join(dir, events)))["oom_kill"]
    }
  end

  defp stats(text) do
    for line <- String.split(text || "", "\n"),
        [k, v] <- [String.split(line)],
        into: %{},
        do: {k, number(v)}
  end

  defp number(text) do
    raw = String.trim(text || "")

    if byte_size(raw) <= 20 do
      case Integer.parse(raw) do
        {n, ""} when n >= 0 and n <= 18_446_744_073_709_551_615 -> n
        _ -> nil
      end
    end
  end
end
