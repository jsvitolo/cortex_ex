defmodule CortexEx.Diagnostics.RabbitMQ.Client do
  @moduledoc false
  @page_size 100
  @columns "name,vhost,state,consumers,messages,messages_ready,messages_unacknowledged,memory,message_stats"

  def collect(config) do
    with {:ok, connection, vhost, dlqs} <- settings(config),
         path = "/api/queues/" <> URI.encode(vhost, &URI.char_unreserved?/1),
         query =
           URI.encode_query(
             page: 1,
             page_size: @page_size,
             pagination: true,
             columns: @columns,
             sort: "name"
           ),
         {:ok, page} <- get(connection, path <> "?" <> query),
         {:ok, rows, total} <- unpack(page) do
      queues =
        for %{"vhost" => ^vhost, "name" => name} = row <- Enum.take(rows, @page_size),
            is_binary(name) and byte_size(name) <= 255,
            do: queue(row, name in dlqs)

      alarms = alarms(connection)

      partial =
        length(queues) < total or alarms == nil or
          Enum.any?(queues, &(is_nil(&1.messages_ready) or is_nil(&1.consumers)))

      %{
        status: if(partial, do: :partial, else: :ok),
        vhost: vhost,
        queues: queues,
        total: total,
        truncated: total > length(queues),
        alarms: alarms
      }
    else
      {:error, reason} -> %{status: :unavailable, reason: reason}
    end
  rescue
    _ -> %{status: :unavailable, reason: :invalid_response}
  catch
    :exit, _ -> %{status: :unavailable, reason: :connection}
  end

  defp settings(config) do
    vhost = Keyword.get(config, :vhost, "/")
    dlqs = Keyword.get(config, :dead_letter_queues, [])

    with url when is_binary(url) <- config[:url],
         {:ok,
          %URI{host: host, scheme: scheme, path: path, userinfo: nil, query: nil, fragment: nil}} <-
           URI.new(url),
         true <- is_binary(host) and host != "" and path in [nil, "/"],
         true <-
           scheme == "https" or (scheme == "http" and host in ["127.0.0.1", "::1", "localhost"]),
         user when is_binary(user) and user != "" <- config[:username],
         false <- String.contains?(user, ":"),
         pass when is_binary(pass) and pass != "" <- config[:password],
         true <-
           is_binary(vhost) and vhost not in ["", ".", "..", "detailed"] and is_list(dlqs) and
             Enum.all?(dlqs, &is_binary/1) do
      auth = Base.encode64(user <> ":" <> pass)
      {:ok, {String.trim_trailing(url, "/"), auth, scheme}, vhost, dlqs}
    else
      _ -> {:error, :invalid_config}
    end
  end

  defp get({url, auth, scheme}, path) do
    headers = [{~c"authorization", String.to_charlist("Basic " <> auth)}]
    opts = [autoredirect: false, timeout: 2000, connect_timeout: 1000]

    opts =
      if scheme == "https",
        do: Keyword.put(opts, :ssl, :httpc.ssl_verify_host_options(true)),
        else: opts

    case :httpc.request(:get, {String.to_charlist(url <> path), headers}, opts,
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _, body}} when byte_size(body) <= 2_000_000 ->
        case Jason.decode(body) do
          {:ok, data} -> {:ok, data}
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

  defp unpack(%{"items" => items, "total_count" => total})
       when is_list(items) and is_integer(total) and total >= 0,
       do: {:ok, items, max(total, length(items))}

  defp unpack(items) when is_list(items), do: {:ok, items, length(items)}
  defp unpack(_), do: {:error, :invalid_response}

  defp alarms(connection) do
    with {:ok, [_ | _] = nodes} <- get(connection, "/api/nodes?columns=mem_alarm,disk_free_alarm"),
         true <-
           Enum.all?(
             nodes,
             &match?(
               %{"mem_alarm" => m, "disk_free_alarm" => d} when is_boolean(m) and is_boolean(d),
               &1
             )
           ) do
      %{
        memory: Enum.any?(nodes, & &1["mem_alarm"]),
        disk: Enum.any?(nodes, & &1["disk_free_alarm"])
      }
    else
      _ -> nil
    end
  end

  defp queue(row, dlq) do
    stats = row["message_stats"]

    %{
      name: row["name"],
      vhost: row["vhost"],
      dead_letter: dlq,
      state: if(is_binary(row["state"]), do: String.slice(row["state"], 0, 40)),
      consumers: count(row["consumers"]),
      messages: count(row["messages"]),
      messages_ready: count(row["messages_ready"]),
      messages_unacknowledged: count(row["messages_unacknowledged"]),
      memory: count(row["memory"]),
      publish_rate: rate(stats, "publish"),
      deliver_rate: rate(stats, "deliver_get"),
      ack_rate: rate(stats, "ack"),
      redeliver_rate: rate(stats, "redeliver")
    }
  end

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_), do: nil

  defp rate(stats, key) do
    field = key <> "_details"

    case stats do
      %{^field => %{"rate" => n}} when is_number(n) and n >= 0 -> n
      _ -> nil
    end
  end
end
