defmodule CortexEx.EventTraceTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  @compile {:no_warn_undefined, :trace}

  defmodule Worker do
    def loop do
      receive do
        {:work, kind} ->
          try do
            perform(kind, "private-argument")
          catch
            _, _ -> :caught
          end

          loop()

        :stop ->
          :ok
      end
    end

    def perform(:ok, _), do: "private-result"
    def perform(:throw, value), do: throw(value)
    def perform(:exit, value), do: exit(value)
    def perform(:error, _), do: raise("private-error")
  end

  setup do
    pid = spawn(Worker, :loop, [])
    on_exit(fn -> Process.exit(pid, :kill) end)
    args = %{"pid" => inspect(pid), "duration_ms" => 1000, "reason" => "INC-53"}

    trace =
      Map.merge(args, %{
        "module" => inspect(Worker),
        "function" => "perform",
        "arity" => 2,
        "exceptions_only" => true
      })

    %{pid: pid, args: args, trace: trace}
  end

  test "rejects invalid scopes, limits and non-boolean filters", %{args: args, trace: trace} do
    for bad <- [nil, "true", 1] do
      assert {:error, _} = Tools.call("trace_calls", %{trace | "exceptions_only" => bad})
    end

    for invalid <- [
          %{"pid" => "all"},
          %{"limit" => 0},
          %{"limit" => 1001},
          %{"exceptions_only" => true},
          %{"duration_ms" => 3001}
        ] do
      assert {:error, _} = Tools.call("message_queues", Map.merge(args, invalid))
    end
  end

  if Code.ensure_loaded?(:trace) do
    defp active?(pid),
      do: Enum.any?(:trace.session_info(pid), &match?({:cortex_ex_events, _}, &1))

    defp wait(fun, n \\ 100)
    defp wait(_, 0), do: flunk("trace state did not change")

    defp wait(fun, n) do
      unless fun.() do
        Process.sleep(5)
        wait(fun, n - 1)
      end
    end

    defp start(pid, tool, args) do
      task = Task.async(fn -> Tools.call(tool, args) end)
      wait(fn -> active?(pid) end)
      task
    end

    defp result(task) do
      assert {:ok, json} = Task.await(task)
      refute json =~ "private"
      Jason.decode!(json)
    end

    test "reports only exception classes on the selected function", %{pid: pid, trace: trace} do
      task = start(pid, "trace_calls", Map.put(trace, "limit", 3))
      for kind <- [:ok, :throw, :exit, :error], do: send(pid, {:work, kind})
      assert %{"count" => 3, "stop" => "limit", "exceptions" => events} = result(task)
      assert Enum.map(events, & &1["class"]) == ~w(throw exit error)
      for event <- events, do: assert(Enum.sort(Map.keys(event)) == ~w(class offset_us))
      refute active?(pid)
    end

    test "ranks only the selected destination and separates arrivals from growth", %{
      pid: pid,
      args: args
    } do
      task = start(pid, "message_queues", Map.put(args, "limit", 5))
      control = self()

      other =
        spawn(fn ->
          send(control, "private-control")
          for _ <- 1..2, do: send(pid, "private-b")
        end)

      assert_receive "private-control"
      for _ <- 1..3, do: send(pid, "private-a")
      report = result(task)

      assert report["top_senders"] == [
               %{"sender" => inspect(self()), "count" => 3},
               %{"sender" => inspect(other), "count" => 2}
             ]

      assert report["distinct_senders"] == 2
      assert report["queue_delta"] == 5
      assert report["stop"] == "limit"
      assert report["messages_per_second"] > 0
    end

    test "a burst stops the capture but preserves the other session", %{pid: pid, args: args} do
      session = :trace.session_create(:independent_messages, self(), [])

      try do
        :trace.process(session, pid, true, [:receive])
        task = start(pid, "message_queues", args)
        for _ <- 1..120, do: send(pid, "private-burst")
        assert %{"stop" => "rate_limit", "count" => 50} = result(task)
        refute active?(pid)
        send(pid, :control)
        assert_receive {:trace, ^pid, :receive, :control}
      after
        :trace.session_destroy(session)
      end
    end

    test "normal returns cannot bypass the exception trace safety budget", %{
      pid: pid,
      trace: trace
    } do
      task = start(pid, "trace_calls", trace)
      for _ <- 1..100, do: send(pid, {:work, :ok})
      assert %{"stop" => "rate_limit", "count" => 0, "exceptions" => []} = result(task)
    end

    test "exit and cancellation release the session", %{pid: pid, args: args} do
      task = start(pid, "message_queues", args)
      Task.shutdown(task, :brutal_kill)
      wait(fn -> not active?(pid) end)

      wait(fn ->
        :global.trans({CortexEx.RuntimeInspection, self()}, fn -> true end, [node()], 0) == true
      end)

      task = start(pid, "message_queues", args)
      send(pid, :stop)
      assert %{"stop" => "process_exit", "queue_delta" => nil} = result(task)
    end
  end
end
