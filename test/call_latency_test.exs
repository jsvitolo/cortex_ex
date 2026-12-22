if Code.ensure_loaded?(:trace) do
  defmodule CortexEx.CallLatencyTest do
    use ExUnit.Case
    alias CortexEx.MCP.Tools

    defmodule Worker do
      use GenServer
      def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
      def init(parent), do: {:ok, parent}

      def handle_call(:block, _, parent) do
        send(parent, :blocked)

        receive do
          :release -> {:reply, :ok, parent}
        end
      end

      def handle_call(:defer, from, parent) do
        send(self(), {:later, from})
        {:noreply, parent}
      end

      def handle_call(:manual, from, parent) do
        GenServer.reply(from, :ok)
        {:noreply, parent}
      end

      def handle_call(:timeout, _, parent), do: {:noreply, parent}
      def handle_call(_, _, parent), do: {:reply, "secret-reply", parent}

      def handle_info({:later, from}, parent) do
        GenServer.reply(from, :ok)
        {:noreply, parent}
      end
    end

    setup do
      pid = start_supervised!({Worker, self()}, restart: :temporary)
      %{pid: pid}
    end

    defp start(pid, duration \\ 350) do
      task =
        Task.async(fn ->
          args = %{"pid" => inspect(pid), "duration_ms" => duration, "reason" => "INC-42"}
          {:ok, json} = Tools.call("call_latency", args, {:member, %{intrusive: true}})
          refute json =~ "secret"
          Jason.decode!(json)
        end)

      wait_for_trace(pid, 100)
      task
    end

    defp wait_for_trace(_, 0), do: flunk("GenServer tracing did not start")

    defp wait_for_trace(pid, n) do
      unless Keyword.has_key?(:trace.session_info(pid), :cortex_ex_latency) do
        Process.sleep(2)
        wait_for_trace(pid, n - 1)
      end
    end

    test "distinguishes a slow callback from the next caller's mailbox wait", %{pid: pid} do
      task = start(pid)
      slow = Task.async(fn -> GenServer.call(pid, :block) end)
      assert_receive :blocked
      req = :gen_server.send_request(pid, {:lookup, "secret-data"})
      Process.sleep(55)
      send(pid, :release)
      assert :ok = Task.await(slow)
      assert {:reply, "secret-reply"} = :gen_server.wait_response(req, 500)
      assert "secret-reply" = GenServer.call(pid, {:lookup, "secret-token"}, :infinity)
      assert "secret-reply" = GenServer.call(pid, "secret-request")
      result = Task.await(task)
      assert result["completed"] == 4
      assert result["peak_in_flight"] == 2
      assert result["completed_busy_pct"] > 0
      assert result["completed_busy_pct"] <= 100
      ops = Map.new(result["operations"], &{&1["operation"], &1})
      assert ops["block"]["handling_us"]["p50"] >= 45_000
      assert ops["lookup"]["count"] == 2
      assert ops["lookup"]["queue_us"]["p95"] >= 45_000
      assert ops["lookup"]["queue_us"]["p50"] < ops["lookup"]["queue_us"]["max"]
      assert ops["lookup"]["handling_us"]["max"] < ops["lookup"]["queue_us"]["p95"]
      assert ops["<other>"]["count"] == 1
      refute Keyword.has_key?(:trace.session_info(pid), :cortex_ex_latency)
    end

    test "deferred replies and timeouts produce no latency samples", %{pid: pid} do
      task = start(pid)
      assert :ok = GenServer.call(pid, :defer)
      assert :ok = GenServer.call(pid, :manual)
      assert catch_exit(GenServer.call(pid, :timeout, 20))

      assert %{"without_direct_reply" => 3, "operations" => [], "completed" => 0} =
               Task.await(task)
    end

    test "window ending during a callback leaves an incomplete call", %{pid: pid} do
      task = start(pid, 150)
      req = :gen_server.send_request(pid, :block)
      assert_receive :blocked
      assert %{"stop" => "duration", "incomplete" => 1, "operations" => []} = Task.await(task)
      send(pid, :release)
      assert {:reply, :ok} = :gen_server.wait_response(req, 500)
    end

    test "requests already queued at the start have no invented arrival time", %{pid: pid} do
      blocked = :gen_server.send_request(pid, :block)
      assert_receive :blocked
      waiting = :gen_server.send_request(pid, :ping)
      assert {:message_queue_len, 1} = Process.info(pid, :message_queue_len)
      task = start(pid, 180)
      send(pid, :release)
      assert {:reply, :ok} = :gen_server.wait_response(blocked, 500)
      assert {:reply, "secret-reply"} = :gen_server.wait_response(waiting, 500)
      assert %{"unmatched_starts" => 1, "completed" => 0} = Task.await(task)
    end

    test "stops when the target exits", %{pid: pid} do
      task = start(pid, 2000)
      GenServer.stop(pid)
      assert %{"stop" => "process_exit"} = Task.await(task, 1000)
    end

    test "caps event collection without disabling another trace", %{pid: pid} do
      session = :trace.session_create(:other_latency_session, self(), [])

      try do
        :trace.process(session, pid, true, [:call, :arity])
        task = start(pid, 2000)
        for _ <- 1..110, do: GenServer.call(pid, :ping)
        assert %{"stop" => "event_limit", "events" => 300, "completed" => 100} = Task.await(task)
        assert {:flags, flags} = :trace.info(session, pid, :flags)
        assert :call in flags
      after
        :trace.session_destroy(session)
      end
    end
  end
end
