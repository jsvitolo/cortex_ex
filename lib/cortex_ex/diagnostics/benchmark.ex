defmodule CortexEx.Diagnostics.Benchmark do
  @moduledoc false

  def compare(left, right, iterations, warmup, timeout) do
    {pid, ref} =
      spawn_monitor(fn ->
        # The watchdog stays active even if the MCP client disconnects.
        {:ok, timer} = :timer.kill_after(timeout, self())

        result =
          if acquire() do
            measure(left, right, iterations, warmup)
          else
            {:error, "A benchmark is already running"}
          end

        :timer.cancel(timer)
        exit({:finished, result})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:finished, result}} -> result
      {:DOWN, ^ref, :process, ^pid, :killed} -> {:error, "Benchmark timed out"}
      {:DOWN, ^ref, :process, ^pid, _} -> {:error, "Benchmark target failed"}
    after
      timeout ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^ref, :process, ^pid, _} -> {:error, "Benchmark timed out"}
        end
    end
  end

  defp acquire do
    Process.register(self(), __MODULE__)
  rescue
    ArgumentError -> false
  end

  defp measure(left, right, iterations, warmup) do
    a = worker(left)
    b = worker(right)

    Enum.each(1..warmup//1, fn _ ->
      sample(a)
      sample(b)
    end)

    {xs, ys, mismatches} =
      Enum.reduce(1..iterations, {[], [], 0}, fn i, {xs, ys, misses} ->
        # Alternate first position, keeping the two timed calls sequential.
        {{v1, x}, {v2, y}} =
          if rem(i, 2) == 1 do
            {sample(a), sample(b)}
          else
            second = sample(b)
            {sample(a), second}
          end

        {[x | xs], [y | ys], if(v1 === v2, do: misses, else: misses + 1)}
      end)

    {:ok,
     %{
       iterations: iterations,
       warmup: warmup,
       equivalent: mismatches == 0,
       mismatches: mismatches,
       baseline: stats(xs),
       candidate: stats(ys)
     }}
  end

  # Separate heaps and process dictionaries. A non-normal coordinator exit
  # terminates both linked workers, including a blocked target.
  defp worker({mod, fun}) do
    owner = self()

    spawn_link(fn ->
      if Code.ensure_loaded?(mod) and function_exported?(mod, fun, 0) do
        loop(owner, mod, fun)
      else
        exit(:invalid_target)
      end
    end)
  end

  defp sample(pid) do
    send(pid, :sample)

    receive do
      {^pid, value, stats} -> {value, stats}
    end
  end

  defp loop(owner, mod, fun) do
    receive do
      :sample ->
        {:reductions, before_count} = Process.info(self(), :reductions)
        start = System.monotonic_time()
        value = invoke(mod, fun)
        elapsed = System.monotonic_time() - start
        {:reductions, after_count} = Process.info(self(), :reductions)

        send(
          owner,
          {self(), value,
           {System.convert_time_unit(elapsed, :native, :nanosecond), after_count - before_count}}
        )

        loop(owner, mod, fun)
    end
  end

  defp invoke(mod, fun) do
    apply(mod, fun, [])
  catch
    _, _ -> exit(:target_failed)
  end

  defp stats(samples) do
    {times, reductions} = Enum.unzip(samples)
    n = length(times)
    total = Enum.sum(times)

    %{
      mean_us: total / n / 1000,
      p95_us: Enum.at(Enum.sort(times), div(95 * n + 99, 100) - 1) / 1000,
      ops_per_second: if(total > 0, do: n * 1_000_000_000 / total),
      mean_reductions: Enum.sum(reductions) / n
    }
  end
end
