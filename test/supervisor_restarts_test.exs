defmodule CortexEx.SupervisorRestartsTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  alias CortexEx.RestartTracker

  @reader {:member, %{read_data: false, write: false, intrusive: false}}
  @data {:member, %{read_data: true, write: false, intrusive: false}}

  defmodule Worker do
    use GenServer
    require Logger
    def start_link(type), do: GenServer.start_link(__MODULE__, type)
    def init(type), do: {:ok, type}

    def handle_cast(:fail, type) do
      Logger.warning("secret warning")
      raise type, "secret exception"
    end
  end

  setup do
    RestartTracker.clear()
    on_exit(fn -> RestartTracker.clear() end)
  end

  defp supervisor(type, policy \\ :permanent) do
    spec = %{id: "secret id", start: {Worker, :start_link, [type]}, restart: policy}

    {:ok, sup} =
      Supervisor.start_link([spec], strategy: :one_for_one, max_restarts: 1, max_seconds: 60)

    Process.unlink(sup)
    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)
    {sup, child(sup)}
  end

  defp child(sup) do
    [{_, pid, _, _}] = Supervisor.which_children(sup)
    pid
  end

  defp wait(fun, n \\ 100) do
    cond do
      fun.() ->
        :ok

      n == 0 ->
        flunk("missing supervisor event")

      true ->
        Process.sleep(10)
        wait(fun, n - 1)
    end
  end

  defp query(name, sup, auth) do
    assert {:ok, json} = Tools.call(name, %{"supervisor_pid" => inspect(sup)}, auth)
    refute json =~ "secret"
    Jason.decode!(json)
  end

  @tag capture_log: true
  test "two concurrent crashes with identical worker modules keep separate stacks and logs" do
    {a, x} = supervisor(ArgumentError)
    {b, y} = supervisor(RuntimeError)
    for pid <- [x, y], do: GenServer.cast(pid, :fail)
    wait(fn -> child(a) != x and child(b) != y and RestartTracker.sample().terminations >= 2 end)

    for {sup, pid, type} <- [{a, x, ArgumentError}, {b, y, RuntimeError}] do
      summary = query("supervisor_restarts", sup, @reader)
      assert [report] = summary["reports"]
      refute Map.has_key?(report, "stack")
      refute Map.has_key?(report, "cause")
      assert [row] = summary["supervisors"]
      assert row["first_observed_child"] == inspect(pid)
      assert %{"remaining" => 0, "at_limit" => true, "restarts" => 1} = row["live"]
      details = query("recent_errors", sup, @data)
      assert [failure] = details["reports"]
      assert failure["cause"] == Atom.to_string(type)
      assert [%{"function" => "handle_cast"} | _] = failure["stack"]
      assert [link] = details["correlations"]
      assert link["evidence"] == "same_child_pid_and_time"
      assert Enum.any?(link["groups"], &(&1["level"] == "warning"))
      assert Enum.all?(link["groups"], &(&1["pid"] == inspect(pid)))
      assert details["recent_log_groups"] == []
    end

    assert RestartTracker.sample().peak_per_supervisor == 1

    assert {:ok, json} =
             Tools.call("recent_errors", %{"child_pid" => inspect(x), "limit" => 1}, @data)

    assert Jason.decode!(json)["matched"] == 1
  end

  @tag capture_log: true
  test "a supervisor exceeding its budget leaves evidence after it exits" do
    {sup, pid} = supervisor(ArgumentError)
    ref = Process.monitor(sup)
    Process.exit(pid, :kill)
    wait(fn -> child(sup) != pid end)
    Process.exit(child(sup), :kill)
    assert_receive {:DOWN, ^ref, :process, ^sup, _}, 1000
    wait(fn -> RestartTracker.sample().intensity_exceeded == 1 end)
    assert RestartTracker.sample().peak_per_supervisor == 2

    on_exit(fn ->
      Supervisor.terminate_child(CortexEx.Supervisor, CortexEx.Recorder)
      Supervisor.restart_child(CortexEx.Supervisor, CortexEx.Recorder)
    end)

    assert {:ok, json} = Tools.call("record", %{"action" => "capture"})
    sample = Jason.decode!(json)["sample"]
    assert "supervisor_restarts" in sample["alerts"]
    assert sample["supervisor_restarts"]["intensity_exceeded"] == 1
    assert [row] = query("supervisor_restarts", sup, @reader)["supervisors"]
    assert row["intensity_exceeded"]
    assert row["live"] == nil
    assert row["first_observed_child"] == inspect(pid)
    assert {:ok, _} = Tools.call("clear_errors", %{})
    assert query("supervisor_restarts", sup, @reader)["matched"] == 0
  end

  @tag capture_log: true
  test "temporary children do not consume restart budget" do
    {sup, pid} = supervisor(ArgumentError, :temporary)
    Process.exit(pid, :kill)
    wait(fn -> RestartTracker.reports(60, sup, nil, false).events != [] end)
    assert RestartTracker.sample().terminations == 0
    assert [row] = query("supervisor_restarts", sup, @reader)["supervisors"]
    assert row["live"]["remaining"] == 1
  end

  @tag capture_log: true
  test "dynamic supervisor reports exclude stale logs and logs after the failure" do
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one, max_seconds: 60})
    {:ok, pid} = DynamicSupervisor.start_child(sup, {Worker, ArgumentError})
    Process.exit(pid, :kill)
    wait(fn -> RestartTracker.sample().terminations == 1 end)
    [e] = RestartTracker.reports(60, sup, pid, false).events

    for offset <- [-2_000_001, -2_000_000, 0, 1] do
      meta = %{
        pid: pid,
        mfa: {Boundary, :test, 0},
        time: DateTime.to_unix(e.at, :microsecond) + offset
      }

      CortexEx.LoggerBackend.log(%{level: :warning, msg: {:string, "secret"}, meta: meta}, %{})
    end

    assert [link] = query("recent_errors", sup, @data)["correlations"]
    assert Enum.find(link["groups"], &(&1["module"] == "Boundary"))["count"] == 2
    assert [row] = query("supervisor_restarts", sup, @reader)["supervisors"]
    assert row["live"]["restarts"] == 1
  end

  @tag tmp_dir: true
  test "locates configured file handlers without including log contents", %{tmp_dir: dir} do
    path = Path.join(dir, "events.log")
    File.write!(path, "secret")

    :ok =
      :logger.add_handler(:restart_test_file, :logger_std_h, %{
        level: :none,
        config: %{type: :file, file: String.to_charlist(path)}
      })

    on_exit(fn -> :logger.remove_handler(:restart_test_file) end)
    assert path in query("recent_errors", self(), @data)["log_files"]
  end

  test "restricts details and validates input before scanning" do
    assert {:error, {:forbidden, :read_data}} = Tools.call("recent_errors", %{}, @reader)

    for args <- [
          %{"limit" => 51},
          %{"window_seconds" => 0},
          %{"supervisor_pid" => "oops"},
          %{"child_pid" => nil},
          %{"file" => "/tmp"}
        ] do
      assert {:error, _} = Tools.call("supervisor_restarts", args, @reader)
    end
  end
end
