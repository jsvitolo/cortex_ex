defmodule CortexEx.Diagnostics.EctoQueries do
  @moduledoc false
  alias CortexEx.{RequestTracker, TelemetryTracker, TelemetryOperations}

  @times [:query_time, :queue_time, :decode_time, :total_time, :duration, :idle_time]

  # Project before sending to the tracker. Do not copy params, result rows,
  # stacktraces, cast_params or adapter options into its mailbox.
  def project(name, measurements, meta) do
    times =
      for {k, v} <- Map.take(measurements, @times),
          is_integer(v) and v >= 0,
          into: %{},
          do: {k, v}

    sql = text(meta[:query], 8192)
    failed = match?({:error, _}, meta[:result])

    repo =
      case meta[:repo] do
        value when is_atom(value) and not is_nil(value) -> inspect(value)
        value -> text(value, 160)
      end

    %{
      name: name,
      times: times,
      sql: sql,
      failed: failed,
      repo: repo,
      source: text(meta[:source], 256),
      request_id: RequestTracker.Plug.current_id()
    }
  end

  # Hash SQL in the tracker, outside the application's query path.
  def entry(%{
        name: name,
        times: times,
        sql: sql,
        failed: failed,
        repo: repo,
        source: source,
        request_id: id
      }) do
    operation =
      TelemetryOperations.project(name, times, %{
        query: sql,
        result: if(failed, do: {:error, nil})
      })

    fingerprint =
      case operation do
        {{:query, key}, _, _} -> key
        _ -> "unknown"
      end

    sample = %{
      request_id: id,
      repo: repo,
      event: Enum.join(name, "."),
      fingerprint: fingerprint,
      failed: failed,
      select: is_binary(sql) and Regex.match?(~r/^\s*select\b/i, sql),
      execution: times[:query_time],
      wait: times[:queue_time]
    }

    # Keep the existing slow_queries SQL field for the default prefix only.
    metadata =
      if name == [:ecto, :repo, :query] do
        %{query: sql, source: source, repo: repo}
      else
        %{operation: fingerprint, failed: failed}
      end

    %{
      name: name,
      operation: operation,
      measurements: times,
      metadata: metadata,
      ecto: sample,
      timestamp: DateTime.utc_now()
    }
  end

  defp text(s, n) when is_binary(s) and byte_size(s) > 0 and byte_size(s) <= n do
    if String.valid?(s), do: :binary.copy(s)
  end

  defp text(_, _), do: nil

  def run(args) when is_map(args) do
    seconds = Map.get(args, "window_seconds", 60)
    limit = Map.get(args, "limit", 20)
    threshold = Map.get(args, "min_repetitions", 3)
    id = args["request_id"]

    with true <- Map.keys(args) -- ~w(window_seconds limit min_repetitions request_id) == [],
         true <- seconds in 1..3600 and limit in 1..100 and threshold in 2..100,
         true <-
           not Map.has_key?(args, "request_id") or
             (is_binary(id) and byte_size(id) <= 64 and id =~ ~r/\Areq-\d+-\d+\z/) do
      {events, capped, attached} = GenServer.call(TelemetryTracker, {:ecto_sample, seconds}, 200)
      completed = GenServer.call(RequestTracker, :completed_ids, 200)
      {linked, unlinked} = Enum.split_with(events, &MapSet.member?(completed, &1.request_id))
      selected = if id, do: Enum.filter(linked, &(&1.request_id == id)), else: linked
      known = Enum.reject(selected, &(&1.fingerprint == "unknown"))

      groups = rank(known, threshold)

      unlinked_groups =
        if id do
          []
        else
          unlinked
          |> Enum.reject(&(&1.fingerprint == "unknown"))
          |> Enum.map(&%{&1 | request_id: nil})
          |> rank(threshold)
        end

      Jason.encode(%{
        window_seconds: seconds,
        min_repetitions: threshold,
        telemetry_attached: attached,
        buffer_capped: capped,
        unlinked_in_window: length(unlinked),
        unlinked_groups: Enum.take(unlinked_groups, limit),
        omitted_unlinked_groups: max(0, length(unlinked_groups) - limit),
        matched_queries: length(selected),
        unknown_fingerprints: length(selected) - length(known),
        requests: length(Enum.uniq_by(selected, & &1.request_id)),
        possible_n_plus_one: Enum.count(groups, & &1.possible_n_plus_one),
        omitted_groups: max(0, length(groups) - limit),
        groups: Enum.take(groups, limit)
      })
    else
      _ -> {:error, "Invalid Ecto options. Use the internal request id from get_recent_requests."}
    end
  catch
    :exit, _ -> {:error, "Ecto telemetry or request history unavailable"}
  end

  def run(_), do: {:error, "Expected an object"}

  defp rank(samples, threshold) do
    samples
    |> Enum.group_by(&Map.take(&1, [:request_id, :repo, :event, :fingerprint]))
    |> Enum.map(fn {key, rows} -> summarize(key, rows, threshold) end)
    |> Enum.sort_by(&{&1.possible_n_plus_one, &1.count, &1.query_ms || 0}, :desc)
  end

  defp summarize(key, rows, threshold) do
    reads = Enum.count(rows, &(&1.select and not &1.failed))

    Map.merge(key, %{
      count: length(rows),
      errors: Enum.count(rows, & &1.failed),
      possible_n_plus_one: not is_nil(key.request_id) and reads >= threshold,
      query_ms: total(rows, :execution),
      queue_ms: total(rows, :wait),
      query_samples: Enum.count(rows, &is_integer(&1.execution)),
      queue_samples: Enum.count(rows, &is_integer(&1.wait))
    })
  end

  defp total(rows, key) do
    values = for row <- rows, is_integer(row[key]), do: row[key]
    if values != [], do: Enum.sum(values) * 1000 / System.convert_time_unit(1, :second, :native)
  end
end
