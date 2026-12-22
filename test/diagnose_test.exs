defmodule CortexEx.DiagnoseTest do
  use ExUnit.Case

  setup do
    CortexEx.Diagnostics.Cache.clear()
  end

  alias CortexEx.Diagnostics
  alias CortexEx.Diagnostics.Cache
  alias CortexEx.MCP.Tools.Diagnose
  alias CortexEx.MCP.{Server, Tools}

  test "dirty CPU backlog does not trigger a normal scheduler alert" do
    assert Diagnostics.normal_run_queue([1, 2, 0, 3, 100], 4) == 6
    assert Diagnostics.normal_run_queue([1, 2, 0, 3], 4) == 6
  end

  @vm %{
    schedulers_online: 4,
    run_queue: 0,
    limits: Map.new([:atom_table, :process_count, :port_count], &{&1, %{used: 79, limit: 100}})
  }
  @info %{
    registered_name: [],
    current_function: {Example, :handle_call, 3},
    message_queue_len: 100,
    memory: 1024,
    reductions: 500,
    at: 1000
  }

  test "read-only callers can inspect a real backlog without exposing messages" do
    assert Enum.any?(
             Tools.list_for({:member, %{write: false, read_data: false}}),
             &(&1.name == "diagnose")
           )

    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    for _ <- 1..1000, do: send(pid, "secret-message-payload")

    assert {:ok, json} =
             Tools.call(
               "diagnose",
               %{"quick" => true},
               {:member, %{write: false, read_data: false}}
             )

    refute json =~ "secret-message-payload"
    report = Jason.decode!(json)
    assert report["mode"] == "quick"
    assert report["status"] == "critical"
    assert report["coverage"]["sampled"] > 0
    assert report["vm"]["memory_bytes"]["total"] > 0
    finding = Enum.find(report["findings"], &(&1["evidence"]["pid"] == inspect(pid)))
    assert finding["type"] == "long_mailbox"
    assert finding["evidence"]["message_queue_len"] == 1000
    refute Map.has_key?(finding["evidence"], "queue_delta")
  end

  test "MCP defaults to two samples" do
    response =
      Server.handle_request(%{
        "method" => "tools/call",
        "id" => 1,
        "params" => %{"name" => "diagnose"}
      })

    assert [%{"text" => json}] = response["result"]["content"]
    assert Jason.decode!(json)["mode"] == "sampled"
  end

  test "invalid arguments fail before collection" do
    for args <- [
          nil,
          %{"quick" => 0},
          %{"limit" => 0},
          %{"limit" => 51},
          %{"limit" => 1.5},
          %{"trace" => true}
        ] do
      assert {:error, reason} = Tools.call("diagnose", args)
      assert is_binary(reason)
    end
  end

  test "healthy samples, including processes that exited, produce no findings" do
    assert %{status: :ok, findings: []} = Diagnostics.report(@vm, %{}, %{self() => @info}, 10)
  end

  test "critical resource limits outrank warnings even when output is capped" do
    vm =
      %{@vm | run_queue: 8}
      |> put_in([:limits, :atom_table, :used], 95)
      |> put_in([:limits, :port_count, :used], 80)

    assert %{status: :critical, finding_count: 3, findings: [%{type: :atom_table}]} =
             Diagnostics.report(vm, %{}, nil, 1)
  end

  test "one finding correlates queue growth, memory and reductions for a PID" do
    initial = %{@info | at: 750, message_queue_len: 50, reductions: 200}
    current = %{@info | memory: 500 * 1024 * 1024}

    assert %{findings: [%{severity: :critical, type: :mailbox_growth, evidence: evidence}]} =
             Diagnostics.report(@vm, %{self() => current}, %{self() => initial}, 10)

    assert evidence.growth_per_second == 200.0
    assert evidence.reductions_delta == 300
    assert evidence.queue_delta == 50
  end

  test "a draining queue is not classified as growing" do
    initial = %{@info | at: 500, message_queue_len: 200}

    assert %{status: :warning, findings: [%{type: :long_mailbox, evidence: %{queue_delta: -100}}]} =
             Diagnostics.report(@vm, %{self() => @info}, %{self() => initial}, 10)
  end

  test "critical resource exhaustion outranks a critical mailbox when output is capped" do
    vm = put_in(@vm, [:limits, :atom_table, :used], 96)
    current = %{@info | message_queue_len: 1000}

    assert %{finding_count: 2, findings: [%{type: :atom_table, severity: :critical}]} =
             Diagnostics.report(vm, %{self() => current}, nil, 1)
  end

  test "resource warnings outrank a mailbox that just reached its warning threshold" do
    vm = put_in(@vm, [:limits, :process_count, :used], 94)

    assert %{findings: [%{type: :process_count}, %{type: :long_mailbox}]} =
             Diagnostics.report(vm, %{self() => @info}, nil, 10)
  end

  test "a small queue increase is not classified as growth" do
    initial = %{@info | at: 750, message_queue_len: 95}

    assert %{findings: [%{type: :long_mailbox, evidence: %{queue_delta: 5}}]} =
             Diagnostics.report(@vm, %{self() => @info}, %{self() => initial}, 10)
  end

  test "a long mailbox in a large process also points at memory" do
    current = %{@info | memory: 200 * 1024 * 1024}

    assert %{findings: [%{type: :long_mailbox, next_step: step}]} =
             Diagnostics.report(@vm, %{self() => current}, nil, 10)

    assert step =~ "Memory is also high"
  end

  test "a concurrent call fails fast instead of scanning again" do
    test_pid = self()

    holder =
      spawn(fn ->
        :global.trans(
          {CortexEx.MCP.Tools.Diagnose, self()},
          fn ->
            send(test_pid, :locked)
            receive do: (:release -> :ok)
          end,
          [node()],
          0
        )
      end)

    assert_receive :locked

    assert {:error, "diagnose is already running" <> _} =
             Tools.call("diagnose", %{"quick" => true})

    send(holder, :release)
  end

  test "large processes are flagged without asserting a leak" do
    current = %{@info | memory: 100 * 1024 * 1024, message_queue_len: 0}

    assert %{status: :warning, findings: [%{type: :large_process}]} =
             Diagnostics.report(@vm, %{self() => current}, nil, 10)
  end

  test "resource scores are relative to the warning threshold within the VM group" do
    vm = put_in(%{@vm | run_queue: 9}, [:limits, :port_count, :used], 94)
    # 94/80 exceeds 9/8, but 94/100 would rank below the run queue.
    assert %{findings: [%{type: :port_count}, %{type: :run_queue}]} =
             Diagnostics.report(vm, %{}, nil, 2)
  end

  test "large samples include processes beyond the first 10,000 without duplicates" do
    :rand.seed(:exsss, {1, 2, 3})
    pids = Enum.to_list(1..20_000)
    sample = Diagnostics.sample_processes(pids)
    assert length(sample) == 10_000
    assert MapSet.size(MapSet.new(sample)) == 10_000
    assert Enum.any?(sample, &(&1 > 10_000))
    assert Diagnostics.sample_processes([self()]) == [self()]
  end

  test "encoding and collection failures return errors and do not poison the cache" do
    assert {:error, "diagnose failed:" <> _} =
             Diagnose.run(true, 10, fn _, _ -> %{findings: [], invalid: <<255>>} end)

    assert :miss = Cache.get(true)

    assert {:error, "diagnose failed: unavailable"} =
             Diagnose.run(true, 10, fn _, _ -> raise "unavailable" end)

    assert :miss = Cache.get(true)
  end

  test "a new limit reuses the same sample and modes remain independent" do
    vm = put_in(%{@vm | run_queue: 9}, [:limits, :port_count, :used], 94)

    assert {:ok, first} =
             Diagnose.run(true, 1, fn true, 50 ->
               Diagnostics.report(vm, %{}, nil, 50)
             end)

    assert %{"cache" => %{"hit" => false}, "findings" => [_], "finding_count" => 2} =
             Jason.decode!(first)

    assert {:ok, second} = Tools.call("diagnose", %{"quick" => true, "limit" => 2})
    assert %{"cache" => %{"hit" => true}, "findings" => [_, _]} = Jason.decode!(second)
    assert :miss = Cache.get(false)
  end

  test "expired samples are replaced on the next call" do
    Agent.update(Cache, fn _ -> %{true => {System.monotonic_time(:millisecond) - 3000, %{}}} end)
    assert {:ok, json} = Tools.call("diagnose", %{"quick" => true})
    assert %{"cache" => %{"hit" => false, "age_ms" => 0}} = Jason.decode!(json)
    assert {:hit, _, _} = Cache.get(true)
  end
end
