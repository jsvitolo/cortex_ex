defmodule CortexEx.RuntimeInspectionTest do
  use ExUnit.Case
  alias CortexEx.MCP.{Tools, Server}
  alias CortexEx.{Audit, Users}
  alias CortexEx.Users.Store.Memory
  import CortexEx.AuthCase, only: [identity: 1]

  defmodule Worker do
    def loop do
      receive do
        :work ->
          compute("secret-argument")
          loop()

        :stop ->
          :ok
      end
    end

    def compute(value), do: :erlang.phash2(value)
  end

  @intrusive {:member, %{write: false, read_data: false, intrusive: true}}
  @writer {:member, %{write: true, read_data: true, intrusive: false}}

  setup do
    pid = spawn(Worker, :loop, [])
    on_exit(fn -> send(pid, :stop) end)
    args = %{"pid" => inspect(pid), "reason" => "INC-42", "duration_ms" => 80}

    trace =
      Map.merge(args, %{
        "module" => inspect(Worker),
        "function" => "compute",
        "arity" => 1,
        "limit" => 3,
        "duration_ms" => 500
      })

    %{pid: pid, args: args, trace: trace}
  end

  test "intrusive permission is independent of write, including deep diagnosis", %{args: args} do
    for tool <- ["profile", "trace_calls", "call_latency"] do
      refute Enum.any?(Tools.list_for(@writer), &(&1.name == tool))
      assert {:error, {:forbidden, :intrusive}} = Tools.call(tool, args, @writer)
    end

    assert {:error, {:forbidden, :intrusive}} = Tools.call("diagnose", %{"deep" => true}, @writer)
    assert {:error, {:forbidden, :write}} = Tools.call("project_eval", %{}, @intrusive)

    schema = fn perms ->
      Enum.find(Tools.list_for(perms), &(&1.name == "diagnose")).inputSchema.properties
    end

    refute Map.has_key?(schema.(@writer), :deep)
    assert Map.has_key?(schema.(@intrusive), :deep)

    assert {:ok, json} =
             Tools.call(
               "diagnose",
               Map.merge(args, %{"deep" => true, "quick" => true}),
               @intrusive
             )

    assert %{"profile" => %{"samples" => n}} = Jason.decode!(json)
    assert n > 0
    assert {:ok, normal} = Tools.call("diagnose", %{"quick" => true}, @writer)
    refute Map.has_key?(Jason.decode!(normal), "profile")
  end

  test "limits, live target and reason are checked before inspection", %{
    pid: pid,
    args: args,
    trace: trace
  } do
    for changes <- [
          %{"duration_ms" => 3001},
          %{"duration_ms" => 0},
          %{"reason" => "  "},
          %{"reason" => String.duplicate("x", 257)},
          %{"pid" => "all"},
          %{"extra" => true}
        ] do
      assert {:error, _} = Tools.call("profile", Map.merge(args, changes))
      assert {:error, _} = Tools.call("call_latency", Map.merge(args, changes))
    end

    for changes <- [%{"module" => "_"}, %{"function" => "_"}, %{"arity" => -1}, %{"limit" => 101}] do
      assert {:error, _} = Tools.call("trace_calls", Map.merge(trace, changes))
    end

    assert {:error, "reason" <> _} =
             Tools.call("diagnose", %{"deep" => true, "pid" => inspect(pid)})

    mon = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^mon, _, _, _}
    assert {:error, _} = Tools.call("profile", args)
  end

  test "sampling reports waiting time separately from work", %{args: args} do
    assert {:ok, json} = Tools.call("profile", args, @intrusive)

    assert %{
             "top_functions" => [top | _],
             "statuses" => %{"waiting" => count},
             "reductions_delta" => delta
           } = Jason.decode!(json)

    assert count > 0 and delta >= 0
    assert top["function"] =~ "Worker"
  end

  test "overlapping inspections fail immediately", %{args: args} do
    :global.trans(
      {CortexEx.RuntimeInspection, self()},
      fn ->
        assert {:error, "A runtime inspection is already running"} = Tools.call("profile", args)
      end,
      [node()],
      0
    )
  end

  if Code.ensure_loaded?(:trace) do
    test "trace ends at the event limit without arguments or disturbing an existing trace", %{
      pid: pid,
      trace: trace
    } do
      session = :trace.session_create(:test_existing, self(), [])

      try do
        :trace.function(session, {Worker, :compute, 1}, true, [:local])
        :trace.process(session, pid, true, [:call, :arity])

        ticker =
          spawn(fn ->
            for _ <- 1..60 do
              send(pid, :work)
              Process.sleep(5)
            end
          end)

        assert {:ok, json} = Tools.call("trace_calls", trace, @intrusive)
        Process.exit(ticker, :kill)
        refute json =~ "secret-argument"
        assert %{"stop" => "limit", "count" => 3, "calls" => [event | _]} = Jason.decode!(json)
        assert event["caller"] =~ "loop"
        assert {:flags, flags} = :trace.info(session, pid, :flags)
        assert :call in flags
        assert_receive {:trace, ^pid, :call, {Worker, :compute, 1}}
      after
        :trace.session_destroy(session)
      end
    end

    test "quiet traces time out and release the node lock", %{trace: trace, args: args} do
      assert {:ok, json} = Tools.call("trace_calls", %{trace | "duration_ms" => 50})
      assert %{"stop" => "duration", "count" => 0} = Jason.decode!(json)
      assert {:ok, _} = Tools.call("profile", args)
    end
  end

  test "grant, revocation, success and denied deep calls are audited", %{args: args} do
    Application.put_env(:cortex_ex, :store, Memory)
    Audit.flush()
    Memory.reset()
    Users.Cache.clear()

    on_exit(fn ->
      Application.delete_env(:cortex_ex, :store)
      Users.Cache.clear()
    end)

    email = "observer@example.org"
    {:ok, _} = Users.add_user(%{email: email, can_write: true}, "admin@example.org")

    request = fn name, arguments ->
      Server.handle_request(
        %{
          "method" => "tools/call",
          "id" => 1,
          "params" => %{"name" => name, "arguments" => arguments}
        },
        identity(email)
      )
    end

    assert request.("diagnose", Map.put(args, "deep", true))["result"]["isError"]
    {:ok, _} = Users.set_can_intrusive(email, true, "admin@example.org")
    refute request.("profile", args)["result"]["isError"]

    refute request.("hot_spots", %{"reason" => "INC-43", "duration_ms" => 200})["result"][
             "isError"
           ]

    {:ok, _} = Users.set_can_intrusive(email, false, "admin@example.org")
    assert request.("trace_calls", args)["result"]["isError"]
    assert request.("call_latency", args)["result"]["isError"]
    Audit.flush()
    records = Memory.audits()

    assert Enum.any?(
             records,
             &match?(
               %{
                 tool_name: "hot_spots",
                 result_status: "ok",
                 metadata: %{reason: "INC-43", enabled: ["hot_spots"]}
               },
               &1
             )
           )

    assert Enum.any?(
             records,
             &match?(%{action: "permission_changed", metadata: %{can_intrusive: true}}, &1)
           )

    assert Enum.any?(
             records,
             &match?(
               %{tool_name: "diagnose", result_status: "denied", metadata: %{enabled: []}},
               &1
             )
           )

    assert Enum.any?(
             records,
             &match?(
               %{
                 tool_name: "profile",
                 result_status: "ok",
                 metadata: %{reason: "INC-42", enabled: ["profile"]}
               },
               &1
             )
           )

    assert Enum.any?(
             records,
             &match?(
               %{
                 tool_name: "call_latency",
                 result_status: "denied",
                 metadata: %{requested: "call_latency", reason: "INC-42"}
               },
               &1
             )
           )

    assert Enum.any?(records, &match?(%{tool_name: "trace_calls", result_status: "denied"}, &1))
  end
end
