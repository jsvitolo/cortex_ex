defmodule CortexEx.BenchmarkTest do
  use ExUnit.Case
  alias CortexEx.{Audit, Users}
  alias CortexEx.Users.Store.Memory
  alias CortexEx.MCP.{Server, Tools}
  import CortexEx.AuthCase, only: [identity: 1]

  @both {:member, %{read_data: false, write: true, intrusive: true}}
  @writer {:member, %{read_data: false, write: true, intrusive: false}}
  @intrusive {:member, %{read_data: true, write: false, intrusive: true}}
  @args %{"baseline" => "first", "candidate" => "second", "iterations" => 3, "warmup" => 2}

  defp config(key, value) do
    old = Application.fetch_env(:cortex_ex, key)
    Application.put_env(:cortex_ex, key, value)

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:cortex_ex, key, v)
        :error -> Application.delete_env(:cortex_ex, key)
      end
    end)
  end

  setup do
    config(:benchmark, %{
      "first" => {__MODULE__, :counter},
      "second" => {__MODULE__, :counter},
      "float" => {__MODULE__, :float},
      "fail" => {__MODULE__, :fail},
      "block" => {__MODULE__, :block}
    })

    Process.register(self(), :cx_benchmark_test)
    :ok
  end

  def counter do
    n = Process.get(:calls, 0) + 1
    Process.put(:calls, n)
    send(:cx_benchmark_test, {self(), n})
    n
  end

  def float, do: counter() * 1.0
  def fail, do: raise("sensitive")

  def block do
    send(:cx_benchmark_test, {:blocked, self()})
    Process.sleep(:infinity)
  end

  defp visible?(perms), do: Enum.any?(Tools.list_for(perms), &(&1.name == "benchmark"))
  defp call(args), do: Tools.call("benchmark", args, @both)

  test "disabled outside test and without an explicit registry" do
    assert visible?(@both)

    try do
      Mix.env(:prod)
      refute visible?(:admin)
      assert {:error, "Unknown tool: benchmark"} = call(@args)
    after
      Mix.env(:test)
    end

    Application.delete_env(:cortex_ex, :benchmark)
    refute visible?(@both)
    assert {:error, "Unknown tool: benchmark"} = call(@args)
  end

  test "both rights required for discovery and dispatch" do
    refute visible?(@writer)
    refute visible?(@intrusive)
    assert {:error, {:forbidden, :intrusive}} = Tools.call("benchmark", @args, @writer)
    assert {:error, {:forbidden, :write}} = Tools.call("benchmark", @args, @intrusive)
    refute_received {_, 1}
  end

  test "isolates processes, excludes warmups, and measures both targets" do
    assert {:ok, json} = call(@args)

    assert %{"equivalent" => true, "mismatches" => 0, "iterations" => 3, "warmup" => 2} =
             report = Jason.decode!(json)

    assert_received {a, 1}
    assert_received {b, 1}
    assert a != b and a != self() and b != self()

    for p <- [a, b] do
      assert_received {^p, 5}
      refute_received {^p, 6}
    end

    for key <- ["baseline", "candidate"] do
      stats = report[key]
      assert stats["mean_us"] >= 0
      assert stats["p95_us"] >= stats["mean_us"]
      assert stats["mean_reductions"] > 0
      assert stats["ops_per_second"] > 0
    end

    assert {:ok, other} = call(%{@args | "candidate" => "float"})
    assert %{"equivalent" => false, "mismatches" => 3} = Jason.decode!(other)
  end

  test "rejects invalid limits, unknown names and caller code before execution" do
    for extra <- [
          %{"iterations" => 0},
          %{"iterations" => 1001},
          %{"warmup" => 101},
          %{"timeout_ms" => 5001},
          %{"timeout_ms" => 0},
          %{"baseline" => "System.halt"},
          %{"candidate" => nil},
          %{"args" => []},
          %{"code" => "sensitive"}
        ] do
      assert {:error, _} = call(Map.merge(@args, extra))
    end

    refute_received {_, 1}
    assert {:error, "Benchmark target failed"} = call(%{@args | "candidate" => "fail"})
  end

  test "timeout includes warmup, stops blocked workers and releases node lock" do
    task =
      Task.async(fn -> call(Map.merge(@args, %{"baseline" => "block", "timeout_ms" => 300})) end)

    assert_receive {:blocked, pid}, 1000
    ref = Process.monitor(pid)
    assert {:error, "A benchmark is already running"} = call(@args)
    assert {:error, "Benchmark timed out"} = Task.await(task, 1500)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
    assert {:ok, _} = call(@args)
  end

  test "MCP audits denial, invalid input and success without submitted arguments" do
    config(:store, Memory)
    Audit.flush()
    Memory.reset()
    Users.Cache.clear()
    on_exit(fn -> Users.Cache.clear() end)
    email = "benchmark@example.org"
    actor = "admin@example.org"
    {:ok, _} = Users.add_user(%{email: email}, actor)

    request = fn args ->
      Server.handle_request(
        %{
          "method" => "tools/call",
          "id" => 1,
          "params" => %{"name" => "benchmark", "arguments" => args}
        },
        identity(email)
      )
    end

    assert request.(@args)["result"]["isError"]
    {:ok, _} = Users.set_can_write(email, true, actor)
    {:ok, _} = Users.set_can_intrusive(email, true, actor)
    assert request.(Map.put(@args, "secret", "sensitive"))["result"]["isError"]
    refute request.(@args)["result"]["isError"]
    Audit.flush()
    entries = Enum.filter(Memory.audits(), &(&1[:tool_name] == "benchmark"))
    assert Enum.map(entries, & &1.result_status) == ~w(denied error ok)
    assert Enum.all?(entries, &(&1.args == %{}))
  end
end
