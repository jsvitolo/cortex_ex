defmodule CortexEx.TelemetryOperations do
  @moduledoc false
  alias CortexEx.TelemetryTracker

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS CONNECT TRACE)

  # Project before structs are converted to inspected text. Never group on
  # literal request paths, URLs, SQL parameters, job args or exception reasons.
  def project(name, m, meta) when is_map(m) and is_map(meta) do
    case identify(name, meta) do
      nil ->
        nil

      {kind, operation, failed} ->
        time = if kind == :query, do: query_time(m), else: m[:duration]

        if is_integer(time) and time >= 0 do
          {{kind, operation}, time, failed}
        end
    end
  rescue
    _ -> nil
  end

  def project(_, _, _), do: nil

  defp identify([:phoenix, :router_dispatch, event], meta) when event in [:stop, :exception] do
    conn = meta[:conn] || %{}
    method = method(meta[:method] || Map.get(conn, :method))
    route = text(meta[:route], "unknown")
    status = meta[:status] || Map.get(conn, :status)
    {:route, method <> " " <> route, event == :exception or status in 500..599}
  end

  defp identify([:oban, :job, event], meta) when event in [:stop, :exception] do
    worker = meta[:worker] || Map.get(meta[:job] || %{}, :worker)

    {:job, text(worker, "unknown"),
     event == :exception or meta[:state] in [:failure, :exhausted, :discard]}
  end

  defp identify([:finch, :request, event], meta) when event in [:stop, :exception] do
    request = meta[:request] || %{}
    verb = method(meta[:method] || Map.get(request, :method))
    private = Map.get(request, :private) || %{}
    operation = text(meta[:operation] || Map.get(private, :cortex_operation), "request")

    status =
      case meta[:result] do
        {:ok, %{status: status}} -> status
        _ -> meta[:status] || Map.get(meta[:response] || %{}, :status)
      end

    {:http, verb <> " " <> operation,
     event == :exception or status in 400..599 or
       not is_nil(meta[:error]) or match?({:error, _}, meta[:result])}
  end

  defp identify(name, meta) do
    if List.last(name) == :query do
      {:query, fingerprint(meta[:query]), match?({:error, _}, meta[:result])}
    end
  end

  defp method(value) do
    verb = String.upcase(text(value, "UNKNOWN"))
    if verb in @methods, do: verb, else: "UNKNOWN"
  end

  defp text(nil, fallback), do: fallback
  defp text(value, fallback) when is_atom(value), do: text(Atom.to_string(value), fallback)

  defp text(value, fallback) when is_binary(value) and byte_size(value) in 1..160 do
    if String.valid?(value) and String.printable?(value), do: :binary.copy(value), else: fallback
  end

  defp text(_, fallback), do: fallback

  # A bounded heuristic for SQL shapes, not a SQL parser. Return only the digest.
  defp fingerprint(sql) when is_binary(sql) and byte_size(sql) in 1..8192 do
    shape =
      sql
      |> String.replace(~r/'(?:''|[^'])*+'|\$[0-9]+|\b[0-9]+(?:\.[0-9]+)?\b/, "?")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
      |> String.downcase(:ascii)

    :crypto.hash(:sha256, shape) |> binary_part(0, 8) |> Base.encode16(case: :lower)
  end

  defp fingerprint(_), do: "unknown"

  def query_time(m) do
    m[:total_time] || m[:duration] ||
      case Map.take(m, [:query_time, :decode_time, :queue_time])
           |> Map.values()
           |> Enum.reject(&is_nil/1) do
        [] -> nil
        times -> if Enum.all?(times, &(is_integer(&1) and &1 >= 0)), do: Enum.sum(times)
      end
  end

  def report(event, seconds, limit) do
    {samples, capped} = TelemetryTracker.operation_sample(event, seconds)

    rows =
      samples
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {{kind, name}, group} ->
        Map.merge(stats(group), %{kind: kind, operation: name})
      end)
      |> Enum.sort_by(&{-&1.p95_ms, -&1.count, &1.kind, &1.operation})

    %{
      window_seconds: seconds,
      retained_samples: length(samples),
      empty: samples == [],
      buffer_capped: capped,
      omitted_operations: max(0, length(rows) - limit),
      operations: Enum.take(rows, limit)
    }
  end

  # Only explicitly named operations can create Prometheus series.
  def validate!(aliases) do
    unless is_map(aliases) and map_size(aliases) <= 8 and
             Enum.all?(aliases, fn
               {label, {kind, operation}}
               when is_binary(label) and kind in [:route, :query, :job, :http] and
                      is_binary(operation) ->
                 Regex.match?(~r/\A[a-z][a-z0-9_]{0,31}\z/, label) and
                   byte_size(operation) in 1..180

               _ ->
                 false
             end),
           do: raise(ArgumentError, "invalid prometheus operations (up to eight static aliases)")

    aliases
  end

  def export(aliases) when aliases == %{}, do: []

  def export(aliases) do
    {samples, _} = TelemetryTracker.operation_sample(nil, 60)
    grouped = Enum.group_by(samples, &elem(&1, 0))
    for {label, key} <- aliases, group = grouped[key], do: {label, stats(group)}
  catch
    :exit, _ -> []
  end

  @doc false
  def stats(group) do
    values = group |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    count = length(values)
    units = System.convert_time_unit(1, :second, :native)
    percentile = fn p -> Enum.at(values, div(count * p + 99, 100) - 1) * 1000 / units end

    %{
      count: count,
      errors: Enum.count(group, &elem(&1, 2)),
      small_sample: count < 100,
      p50_ms: percentile.(50),
      p95_ms: percentile.(95),
      p99_ms: percentile.(99),
      max_ms: percentile.(100)
    }
  end
end
