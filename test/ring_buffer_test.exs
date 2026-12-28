defmodule CortexEx.RingBufferTest do
  use ExUnit.Case, async: false

  alias CortexEx.{LoggerBackend, RequestTracker, RingBuffer, TelemetryTracker}

  defp fill(buffer, range), do: Enum.reduce(range, buffer, &RingBuffer.push(&2, &1))

  # Private tables can only be read by their owner.
  defp stored(server, key) do
    parent = self()

    :sys.replace_state(server, fn state ->
      send(parent, {:stored, RingBuffer.to_list(Map.fetch!(state, key))})
      state
    end)

    assert_receive {:stored, entries}
    entries
  end

  test "keeps only the newest entries, newest first" do
    buffer = fill(RingBuffer.new(:ring, 3), 1..3)
    assert RingBuffer.to_list(buffer) == [3, 2, 1]

    buffer = fill(buffer, 4..10)
    assert RingBuffer.to_list(buffer) == [10, 9, 8]
    assert Enum.to_list(RingBuffer.stream(buffer)) == [10, 9, 8]
    assert :ets.info(buffer.table, :size) == 3
    assert RingBuffer.take(buffer, 2) == [10, 9]
    assert RingBuffer.take(buffer, 0) == []
    # Same semantics as Enum.take/2 on the previous list buffers.
    assert RingBuffer.take(buffer, -1) == [8]

    buffer = RingBuffer.clear(buffer)
    assert RingBuffer.to_list(buffer) == []
    assert RingBuffer.to_list(fill(buffer, 1..5)) == [5, 4, 3]
  end

  test "detach releases only slices of larger binaries" do
    body = String.duplicate("x", 100_000)
    slice = binary_part(body, 0, 100)
    assert :binary.referenced_byte_size(slice) == 100_000
    assert :binary.referenced_byte_size(RingBuffer.detach(slice)) == 100
    assert RingBuffer.detach(slice) == slice
    assert RingBuffer.detach(body) == body
  end

  describe "request history" do
    setup do
      RequestTracker.clear_requests()
      on_exit(&RequestTracker.clear_requests/0)
    end

    test "does not pin request bodies" do
      body = String.duplicate("a", 200) <> String.duplicate("b", 500_000)
      conn = Plug.Test.conn(:post, "/orders")
      slice = binary_part(body, 0, 200)
      conn = %{conn | params: %{"name" => slice, "nested" => [%{"v" => slice}]}}
      RequestTracker.track_request(conn, 5)

      assert [%{params: %{"name" => name, "nested" => [%{"v" => nested}]}}] =
               stored(RequestTracker, :requests)

      assert name == slice and nested == slice
      assert :binary.referenced_byte_size(name) < 1_000
      assert :binary.referenced_byte_size(nested) < 1_000
    end

    test "records uploads and never fails the host request" do
      tracker = Process.whereis(RequestTracker)
      upload = %Plug.Upload{path: "/tmp/x", filename: "report.csv", content_type: "text/csv"}
      conn = %{Plug.Test.conn(:post, "/upload") | params: %{"file" => upload}}

      assert :ok = RequestTracker.track_request(conn, 5)

      assert [%{path: "/upload", params: %{"file" => file}}] =
               RequestTracker.get_recent_requests()

      assert file =~ "report.csv"
      assert {:ok, _} = Jason.encode(%{"file" => file})

      assert :ok = RequestTracker.track_request(%{conn | remote_ip: :invalid, params: nil}, 5)
      assert :ok = RequestTracker.track_request(%{}, 5)
      assert Process.whereis(RequestTracker) == tracker
    end

    test "sends a projection, not the conn" do
      conn = Plug.Test.conn(:get, "/lab") |> Plug.Conn.assign(:rows, Enum.to_list(1..50_000))

      task =
        Task.async(fn ->
          receive do: (:go -> :ok)
          RequestTracker.track_request(conn, 5)

          TelemetryTracker.handle_event(
            [:phoenix, :router_dispatch, :stop],
            %{duration: 1},
            %{conn: conn, route: "/lab"},
            nil
          )
        end)

      :erlang.trace(task.pid, true, [:send])
      send(task.pid, :go)
      Task.await(task)
      :erlang.trace_delivered(task.pid)
      assert_receive {:trace_delivered, _, _}

      assert_received {:trace, _, :send, {:"$gen_cast", {:track, entry}}, _}
      assert_received {:trace, _, :send, {:"$gen_cast", {:entry, event}}, _}
      assert entry.path == "/lab"
      assert event.operation == {{:route, "GET /lab"}, 1, false}
      assert is_binary(event.metadata.conn)
      assert :erts_debug.flat_size({entry, event}) < 1_000
    end
  end

  test "trackers stay bounded with little process heap" do
    on_exit(fn ->
      TelemetryTracker.clear()
      LoggerBackend.clear_logs()
    end)

    for i <- 1..5_200 do
      TelemetryTracker.record([:ecto, :repo, :query], %{total_time: i}, %{query: "SELECT #{i}"})
      LoggerBackend.log(%{level: :info, msg: {:string, "line #{i}"}, meta: %{pid: self()}}, %{})
    end

    events = TelemetryTracker.get_metrics(nil, 2_000)
    assert length(events) == 2_000
    assert [%{metadata: %{query: "SELECT 5200"}} | _] = events
    assert List.last(events).metadata.query == "SELECT 3201"

    logs = LoggerBackend.get_logs(tail: 10_000)
    assert length(logs) == 5_000

    for server <- [TelemetryTracker, LoggerBackend] do
      :sys.get_state(server)
      pid = Process.whereis(server)
      :erlang.garbage_collect(pid)
      assert {:memory, bytes} = Process.info(pid, :memory)
      assert bytes < 200_000
    end
  end
end
