defmodule CortexEx.RunCheckTest do
  use ExUnit.Case
  alias CortexEx.{Diagnostics, LoggerBackend}
  alias CortexEx.Diagnostics.Cache
  alias CortexEx.MCP.Tools
  alias CortexEx.MCP.Tools.Diagnose

  @reader {:member, %{write: false, read_data: false, intrusive: false}}
  @writer {:member, %{write: true, read_data: true, intrusive: false}}
  @active {:member, %{write: false, read_data: false, intrusive: true}}
  @passive ~w(queues calls supervisors ets memory processes atoms ports logs distribution schedulers vm_config postgrex rabbitmq broadway bandit cowboy ranch mnesia emqx telemetry_handlers)

  setup do
    Cache.clear()
    on_exit(fn -> Cache.clear() end)
  end

  defp schema(perms), do: Enum.find(Tools.list_for(perms), &(&1.name == "run_check")).inputSchema

  defp run(name, args \\ %{}) do
    assert {:ok, json} = Tools.call("run_check", Map.put(args, "check", name), @reader)
    Jason.decode!(json)
  end

  test "every passive check works independently without writing the diagnose cache" do
    assert schema(@reader).required == ["check"]
    assert Enum.sort(schema(@reader).properties.check.enum) == Enum.sort(@passive)

    for check <- @passive do
      result = run(check, %{"quick" => true, "limit" => 1})
      assert result["check"] == check
      assert result["mode"] == "quick"
      assert length(result["findings"]) <= 1
      assert result["finding_count"] >= length(result["findings"])
      assert is_map(result["details"])
      refute Map.has_key?(result, "conclusions")
    end

    assert Cache.get(true) == :miss
    assert Cache.get(false) == :miss
  end

  test "catalog rejects unknown checks, operations and parameters even for admins" do
    for args <- [
          nil,
          %{},
          %{"check" => 123},
          %{"check" => "unknown"},
          %{"check" => "force_gc"},
          %{"check" => "project_eval"},
          %{"check" => "trace_calls"},
          %{"check" => "run_check"},
          %{"check" => "atoms", "limit" => 51},
          %{"check" => "logs", "quick" => 1},
          %{"check" => "memory", "deep" => true},
          %{"check" => "memory", "duration_ms" => 50},
          %{"check" => "scheduler_time", "reason" => "test", "quick" => true},
          %{"check" => "distribution", "nodes" => ["other"]}
        ] do
      assert {:error, _} = Tools.call("run_check", args)
    end
  end

  test "active checks reuse existing access, reason and duration validation" do
    for check <- ~w(scheduler_time long_schedules) do
      args = %{"check" => check, "duration_ms" => 50}

      for perms <- [@reader, @writer] do
        refute check in schema(perms).properties.check.enum
        refute Map.has_key?(schema(perms).properties, :reason)
        assert {:error, {:forbidden, :intrusive}} = Tools.call("run_check", args, perms)
      end

      assert check in schema(@active).properties.check.enum
      assert {:error, "reason" <> _} = Tools.call("run_check", args, @active)

      assert {:error, "duration_ms" <> _} =
               Tools.call(
                 "run_check",
                 Map.merge(args, %{"duration_ms" => 1, "reason" => "INC-54"}),
                 @active
               )
    end

    assert {:ok, json} =
             Tools.call(
               "run_check",
               %{"check" => "scheduler_time", "duration_ms" => 50, "reason" => "INC-54"},
               @active
             )

    assert %{"check" => "scheduler_time", "mode" => "intrusive", "details" => %{"pools" => _}} =
             Jason.decode!(json)
  end

  test "fresh mailbox readings preserve cached diagnosis and never return messages" do
    Cache.put(true, %{sentinel: true})
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    for _ <- 1..1000, do: send(pid, "private-message")
    report = run("queues")
    assert report["mode"] == "sampled"
    assert report["status"] == "critical"
    assert report["details"]["coverage"]["sampled"] <= 10_000
    finding = Enum.find(report["findings"], &(&1["evidence"]["pid"] == inspect(pid)))
    assert finding["evidence"]["queue_delta"] == 0
    refute inspect(report) =~ "private-message"
    assert {:hit, %{sentinel: true}, _} = Cache.get(true)
    assert %{"details" => %{"limits" => limits}} = run("atoms")
    assert Map.keys(limits) == ["atom_table"]
  end

  test "identical samples retain severity, evidence and ranking from diagnose" do
    vm = %{
      schedulers_online: 4,
      run_queue: 9,
      limits: %{
        atom_table: %{used: 95, limit: 100},
        process_count: %{used: 1, limit: 100},
        port_count: %{used: 1, limit: 100}
      }
    }

    current = %{
      self() => %{
        message_queue_len: 200,
        reductions: 1,
        memory: 512,
        registered_name: [],
        current_function: {Example, :loop, 0},
        at: 900
      }
    }

    full = Diagnostics.report(vm, current, nil, 10)

    for {type, items} <- [
          {:atom_table, Diagnostics.resource_findings(Map.take(vm.limits, [:atom_table]))},
          {:run_queue, Diagnostics.scheduler_findings(vm)},
          {:long_mailbox, Diagnostics.process_findings(current, nil, :queues)}
        ] do
      assert Diagnostics.rank(items, 1).findings == Enum.filter(full.findings, &(&1.type == type))
    end
  end

  test "logs expose only aggregate levels and distribution stays on the local allowlist" do
    send(
      LoggerBackend,
      {:log_entry,
       %{
         level: :error,
         timestamp: DateTime.utc_now(),
         pid: inspect(self()),
         message: "private-log"
       }}
    )

    on_exit(fn -> LoggerBackend.clear_logs() end)
    logs = run("logs")

    assert is_integer(logs["details"]["counts"]["error"]) and
             logs["details"]["counts"]["error"] >= 1

    refute inspect(logs) =~ "private-log"
    allowed = CortexEx.Cluster.names()
    links = run("distribution")["details"]["links"]
    assert map_size(links) <= 8
    assert Enum.all?(Map.keys(links), &(&1 in allowed))
  end

  test "sampled checks report real deltas and single reads skip the sample interval" do
    assert %{"mode" => "sampled", "details" => %{"gc_pressure" => %{"elapsed_ms" => ms}}} =
             run("memory")

    assert ms >= 250

    assert %{"mode" => "quick", "details" => %{"gc_pressure" => nil}} =
             run("memory", %{"quick" => true})

    assert %{"mode" => "quick", "details" => %{"run_queue" => _, "schedulers_online" => _}} =
             run("schedulers")

    assert %{"mode" => "sampled", "details" => %{"cpu" => %{"top_processes" => _}}} =
             run("processes")

    assert %{"mode" => "sampled"} = run("calls")
  end

  test "shares the diagnose lock" do
    :global.trans(
      {Diagnose, self()},
      fn ->
        assert {:error, "diagnose is already running" <> _} =
                 Task.async(fn -> Tools.call("run_check", %{"check" => "ets"}, @reader) end)
                 |> Task.await()
      end,
      [node()],
      0
    )
  end
end
