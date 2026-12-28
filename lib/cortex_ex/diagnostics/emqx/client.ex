defmodule CortexEx.Diagnostics.EMQX.Client do
  @moduledoc false

  @gauges [
    connections: {"stats", "emqx_live_connections_count"},
    sessions: {"stats", "emqx_sessions_count"},
    vm_queued_messages: {"metrics", "emqx_vm_process_messages_in_queues"},
    vm_run_queue: {"metrics", "emqx_vm_run_queue"}
  ]
  @counters [
    queue_full: {"delivery", "emqx_delivery_dropped_queue_full"},
    delivery_dropped: {"delivery", "emqx_delivery_dropped"},
    messages_dropped: {"messages", "emqx_messages_dropped"},
    no_subscribers: {"messages", "emqx_messages_dropped_no_subscribers"},
    session_takeovers: {"session", "emqx_session_takenover"},
    session_discards: {"session", "emqx_session_discarded"}
  ]
  @overload [
    overload_timeouts: {"olp", "emqx_overload_protection_delay_timeout"},
    overload_new_connections: {"olp", "emqx_overload_protection_new_conn"}
  ]

  def collect(config) do
    with {:ok, url, headers, options} <- settings(config),
         {:ok, status} <- get(url <> "/status?format=json", [], options),
         {:ok, version, source} <- identity(status, url),
         {:ok, stats} <- get(url <> "/api/v5/prometheus/stats", headers, options),
         {:ok, sample} <- metrics(stats) do
      {:ok, source, Map.put(sample, :version, version)}
    end
  rescue
    _ -> {:error, :invalid_config}
  catch
    :exit, _ -> {:error, :connection}
  end

  defp settings(config) do
    with url when is_binary(url) <- config[:url],
         {:ok,
          %URI{host: host, scheme: scheme, path: path, userinfo: nil, query: nil, fragment: nil}} <-
           URI.new(url),
         true <- is_binary(host) and host != "" and path in [nil, "/"],
         true <-
           scheme == "https" or (scheme == "http" and host in ["127.0.0.1", "localhost", "::1"]),
         {:ok, headers} <- auth(config[:api_key], config[:api_secret]) do
      opts = [autoredirect: false, timeout: 2000, connect_timeout: 1000]

      opts =
        if scheme == "https",
          do: Keyword.put(opts, :ssl, :httpc.ssl_verify_host_options(true)),
          else: opts

      {:ok, String.trim_trailing(url, "/"), headers, opts}
    else
      _ -> {:error, :invalid_config}
    end
  end

  defp auth(nil, nil), do: {:ok, []}

  defp auth(key, secret)
       when is_binary(key) and key != "" and is_binary(secret) and secret != "" do
    unless String.contains?(key, ":") do
      value = Base.encode64(key <> ":" <> secret)
      {:ok, [{~c"authorization", String.to_charlist("Basic " <> value)}]}
    end
  end

  defp auth(_, _), do: :invalid

  defp get(url, headers, opts) do
    request = {String.to_charlist(url), [{~c"accept", ~c"application/json"} | headers]}

    case :httpc.request(:get, request, opts, body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} when byte_size(body) <= 1_000_000 ->
        case Jason.decode(body) do
          {:ok, obj} when is_map(obj) -> {:ok, obj}
          _ -> {:error, :invalid_response}
        end

      {:ok, {{_, 200, _}, _, _}} ->
        {:error, :response_too_large}

      {:ok, {{_, status, _}, _, _}} when status in [401, 403] ->
        {:error, :access_denied}

      {:ok, _} ->
        {:error, :http_error}

      _ ->
        {:error, :connection}
    end
  end

  defp identity(
         %{
           "broker_status" => "started",
           "app_status" => "running",
           "rel_vsn" => version,
           "node_name" => node
         },
         url
       )
       when is_binary(version) and byte_size(version) <= 64 and is_binary(node) and node != "" do
    case Regex.run(~r/\A[vVeE]?([56]\.\d+\.\d+)(?:[-+].*)?\z/, version) do
      [_, release] -> {:ok, release, :crypto.hash(:sha256, [url, 0, node, 0, version])}
      _ -> {:error, :unsupported_version}
    end
  end

  defp identity(_, _), do: {:error, :broker_unavailable}

  defp metrics(stats) do
    gauges = extract(stats, @gauges)
    counters = extract(stats, @counters)
    overload = extract(stats, @overload)

    cond do
      map_size(counters) == 0 and map_size(gauges) == 0 ->
        {:error, :invalid_response}

      true ->
        complete = map_size(counters) == length(@counters) and map_size(gauges) == length(@gauges)

        {:ok,
         %{
           status: if(complete, do: :ok, else: :partial),
           gauges: gauges,
           counters: Map.merge(counters, overload),
           overload_available: map_size(overload) == length(@overload)
         }}
    end
  end

  defp extract(stats, fields) do
    for {field, {group, key}} <- fields,
        section = stats[group],
        is_map(section),
        value = section[key],
        is_integer(value) and value >= 0,
        into: %{},
        do: {field, value}
  end
end
