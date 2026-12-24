defmodule CortexEx.Diagnostics.PhoenixHealth do
  @moduledoc false

  def requests(from, to) do
    events = GenServer.call(CortexEx.RequestTracker, :diagnostic_sample, 100)

    durations =
      for %{timestamp: t, endpoint: name, duration_ms: ms} <- events,
          DateTime.compare(t, from) != :lt,
          DateTime.compare(t, to) != :gt,
          is_number(ms),
          do: {name, ms}

    slow =
      durations
      |> Enum.filter(fn {_, ms} -> ms >= 500 end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {name, values} ->
        %{endpoint: name, count: length(values), max_ms: Enum.max(values)}
      end)
      |> Enum.sort_by(& &1.max_ms, :desc)
      |> Enum.take(10)

    n = length(durations)

    p95 =
      if n > 0,
        do: durations |> Enum.map(&elem(&1, 1)) |> Enum.sort() |> Enum.at(ceil(n * 0.95) - 1)

    %{status: :ok, tracked: n, p95_ms: p95, slow_endpoints: slow}
  catch
    :exit, _ -> %{status: :unavailable}
  end

  def routers do
    # Keep BEAM paths out of the heap-limited HTTP collector.
    modules = :erlang.loaded()

    endpoints =
      for m <- modules,
          function_exported?(m, :__sockets__, 0),
          function_exported?(m, :server_info, 1),
          do: %{endpoint: inspect(m), running: is_pid(Process.whereis(m))}

    routers =
      for m <- modules,
          function_exported?(m, :__routes__, 0),
          function_exported?(m, :__match_route__, 3),
          do: m

    results =
      for m <- Enum.take(routers, 10) do
        routes = m.__routes__()

        %{
          router: inspect(m),
          routes: length(routes),
          truncated: length(routes) > 500,
          possible_shadows: shadows(Enum.take(routes, 500))
        }
      end

    %{
      endpoints: Enum.take(endpoints, 20),
      routers: results,
      truncated: length(routers) > 10 or length(endpoints) > 20
    }
  end

  # Phoenix route tables omit host constraints. Report candidates only.
  def shadows(routes) do
    rows = Enum.map(routes, fn r -> {r, String.split(r.path, "/", trim: true)} end)

    rows
    |> Stream.with_index()
    |> Stream.flat_map(fn {{route, segments}, index} ->
      earlier =
        rows
        |> Stream.take(index)
        |> Enum.find(fn {prior, pattern} ->
          (prior.verb == route.verb or prior.verb == :*) and covers?(pattern, segments)
        end)

      case earlier do
        {prior, _} -> [%{method: to_string(route.verb), path: route.path, earlier: prior.path}]
        nil -> []
      end
    end)
    |> Enum.take(20)
  end

  defp covers?([], []), do: true
  defp covers?(["*" <> _], _), do: true

  defp covers?([head | rest], [seg | tail]) do
    (head == seg or (String.starts_with?(head, ":") and not String.starts_with?(seg, "*"))) and
      covers?(rest, tail)
  end

  defp covers?(_, _), do: false
end
