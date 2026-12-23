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

  @reader {:member, %{write: false, read_data: false, intrusive: false}}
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

  test "only active operations require intrusive access, even for writers", %{args: args} do
    for perms <- [@reader, @writer],
        name <-
          ~w(profile_functions trace_calls call_latency force_gc telemetry_handlers_watch bandit_watch trace_port scheduler_time long_schedules message_queues) do
      refute Enum.any?(Tools.list_for(perms), &(&1.name == name))
      assert {:error, {:forbidden, :intrusive}} = Tools.call(name, args, perms)

      assert "reason" in Enum.find(Tools.list_for(@intrusive), &(&1.name == name)).inputSchema.required
    end

    assert {:error, {:forbidden, :write}} = Tools.call("project_eval", %{}, @intrusive)
  end

  test "members can sample without a reason, with no cache contamination", %{args: args} do
    schemas = Map.new(Tools.list_for(@reader), &{&1.name, &1.inputSchema})
    assert schemas["diagnose"].properties.deep.default == false
    assert schemas["profile"].required == ["pid"]
    assert schemas["hot_spots"].required == []
    args = Map.delete(args, "reason")
    assert {:ok, _} = Tools.call("profile", args, @reader)

    assert {:ok, json} =
             Tools.call("diagnose", Map.merge(args, %{"deep" => true, "quick" => true}), @reader)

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

    assert {:error, "Unexpected parameter"} =
             Tools.call("profile_functions", Map.put(trace, "exceptions_only", true))

    for changes <- [%{"module" => "_"}, %{"function" => "_"}, %{"arity" => -1}, %{"limit" => 101}] do
      assert {:error, _} = Tools.call("trace_calls", Map.merge(trace, changes))
      assert {:error, _} = Tools.call("profile_functions", Map.merge(trace, changes))
    end

    for {tool, input} <- [
          {"trace_calls", trace},
          {"profile_functions", trace},
          {"message_queues", args},
          {"call_latency", args},
          {"force_gc", Map.take(args, ["pid"])}
        ] do
      assert {:error, "reason" <> _} = Tools.call(tool, Map.delete(input, "reason"), @intrusive)
    end

    for input <- [
          %{"pid" => "all"},
          %{"duration_ms" => 500},
          %{"reason" => " "},
          %{"reason" => nil}
        ] do
      assert {:error, _} =
               Tools.call(
                 "force_gc",
                 Map.merge(Map.delete(args, "duration_ms"), input),
                 @intrusive
               )
    end

    for tool <- ~w(profile hot_spots diagnose) do
      assert {:error, _} = Tools.call(tool, %{"force_gc" => true}, :admin)
    end

    assert {:error, _} =
             Tools.call(
               "diagnose",
               Map.merge(args, %{"deep" => true, "force_gc" => true}),
               :admin
             )

    mon = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^mon, _, _, _}
    assert {:error, _} = Tools.call("profile", args)
    assert {:error, _} = Tools.call("force_gc", Map.delete(args, "duration_ms"), @intrusive)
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

        assert {:error, "A runtime inspection is already running"} =
                 Tools.call("force_gc", Map.delete(args, "duration_ms"), @intrusive)
      end,
      [node()],
      0
    )
  end

  if Code.ensure_loaded?(:trace) do
    test "a passive profile cannot trigger GC, an authorized request triggers a major GC", %{
      pid: pid,
      args: args
    } do
      session = :trace.session_create(:observe_gc, self(), [])

      try do
        :trace.process(session, pid, true, [:garbage_collection])
        gc = Map.delete(args, "duration_ms")
        assert {:ok, _} = Tools.call("profile", Map.delete(args, "reason"), @reader)
        assert {:error, {:forbidden, :intrusive}} = Tools.call("force_gc", gc, @writer)
        refute_receive {:trace, ^pid, :gc_major_start, _}, 30
        assert {:ok, json} = Tools.call("force_gc", gc, @intrusive)
        assert %{"type" => "major", "completed" => true} = Jason.decode!(json)
        assert_receive {:trace, ^pid, :gc_major_start, _}, 500
      after
        :trace.session_destroy(session)
      end
    end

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

  test "passive reads and GC attempts are audited across permission changes", %{args: args} do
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

    gc = Map.delete(args, "duration_ms")
    functions = Map.put(args, "module", inspect(Worker))
    assert request.("profile_functions", functions)["result"]["isError"]

    watch = %{
      "event" => ["phoenix", "endpoint", "stop"],
      "duration_ms" => 80,
      "reason" => "INC-44"
    }

    exceptions =
      Map.merge(args, %{
        "module" => inspect(Worker),
        "function" => "compute",
        "arity" => 1,
        "exceptions_only" => true
      })

    assert request.("message_queues", args)["result"]["isError"]
    assert request.("trace_calls", exceptions)["result"]["isError"]
    assert request.("telemetry_handlers_watch", watch)["result"]["isError"]
    assert request.("bandit_watch", Map.delete(watch, "event"))["result"]["isError"]
    window = Map.delete(watch, "event")
    scheduler_check = Map.put(window, "check", "scheduler_time")
    assert request.("run_check", scheduler_check)["result"]["isError"]

    for name <- ~w(trace_port scheduler_time long_schedules) do
      assert request.(name, window)["result"]["isError"]
    end

    refute request.(
             "diagnose",
             Map.merge(args, %{"deep" => true, "quick" => true}) |> Map.delete("reason")
           )["result"]["isError"]

    assert request.("force_gc", gc)["result"]["isError"]
    {:ok, _} = Users.set_can_intrusive(email, true, "admin@example.org")
    assert request.("force_gc", Map.delete(gc, "reason"))["result"]["isError"]
    refute request.("force_gc", gc)["result"]["isError"]
    refute request.("telemetry_handlers_watch", watch)["result"]["isError"]
    refute request.("bandit_watch", window)["result"]["isError"]
    refute request.("scheduler_time", window)["result"]["isError"]
    refute request.("run_check", scheduler_check)["result"]["isError"]
    Audit.flush()
    checks = Enum.filter(Memory.audits(), &(&1[:tool_name] == "run_check"))
    assert Enum.map(checks, & &1.result_status) == ["denied", "ok"]
    assert List.last(checks).args == scheduler_check

    assert %{access: :intrusive, requested: "scheduler_time", enabled: ["scheduler_time"]} =
             List.last(checks).metadata

    if Code.ensure_loaded?(:trace) do
      for {name, input} <- [
            {"profile_functions", functions},
            {"message_queues", args},
            {"trace_calls", exceptions}
          ] do
        refute request.(name, input)["result"]["isError"]
        Audit.flush()
        entries = Enum.filter(Memory.audits(), &(&1[:tool_name] == name))
        assert Enum.map(entries, & &1.result_status) == ["denied", "ok"]
        assert List.last(entries).args == input
      end
    end

    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :system, 3) do
      long = Map.put(window, "threshold_ms", 20)
      refute request.("long_schedules", long)["result"]["isError"]
      Audit.flush()

      assert Enum.any?(
               Memory.audits(),
               &(&1[:tool_name] == "long_schedules" and &1.result_status == "ok" and
                   &1.args == long)
             )
    end

    if Code.ensure_loaded?(:trace) and function_exported?(:trace, :port, 4) do
      {:ok, port} = :gen_udp.open(0, ip: {127, 0, 0, 1})
      trace_args = watch |> Map.delete("event") |> Map.put("port", inspect(port))
      refute request.("trace_port", trace_args)["result"]["isError"]
      :gen_udp.close(port)
      Audit.flush()

      assert Enum.any?(Memory.audits(), fn entry ->
               entry[:tool_name] == "trace_port" and entry.result_status == "ok" and
                 entry.args == trace_args
             end)
    end

    refute request.("profile", args)["result"]["isError"]

    refute request.("hot_spots", %{"reason" => "INC-43", "duration_ms" => 200})["result"][
             "isError"
           ]

    {:ok, _} = Users.set_can_intrusive(email, false, "admin@example.org")
    assert request.("force_gc", gc)["result"]["isError"]
    assert request.("trace_calls", args)["result"]["isError"]
    assert request.("call_latency", args)["result"]["isError"]
    Audit.flush()
    records = Memory.audits()
    assert Enum.any?(records, &match?(%{tool_name: "trace_port", result_status: "denied"}, &1))
    http = Enum.filter(records, &(&1[:tool_name] == "bandit_watch"))
    assert Enum.map(http, & &1.result_status) == ["denied", "ok"]
    watches = Enum.filter(records, &(&1[:tool_name] == "telemetry_handlers_watch"))
    assert Enum.map(watches, & &1.result_status) == ["denied", "ok"]
    assert List.last(watches).args["event"] == watch["event"]
    attempts = Enum.filter(records, &(&1[:tool_name] == "force_gc"))
    assert Enum.map(attempts, & &1.result_status) == ["denied", "error", "ok", "denied"]

    assert Enum.at(attempts, 2).metadata == %{
             requested: "force_gc",
             enabled: ["force_gc"],
             reason: "INC-42",
             access: :intrusive
           }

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
               %{
                 tool_name: "diagnose",
                 result_status: "ok",
                 metadata: %{enabled: ["profile"], reason: nil, access: :read}
               },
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
