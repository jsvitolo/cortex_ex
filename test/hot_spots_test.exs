defmodule CortexEx.HotSpotsTest do
  use ExUnit.Case

  alias CortexEx.MCP.Tools
  alias CortexEx.RuntimeInspection.HotSpots

  @args %{"reason" => "INC-43", "duration_ms" => 300, "limit" => 3}
  @perms {:member, %{intrusive: true, write: false, read_data: false}}

  def spin(secret) do
    receive do
      :stop -> :ok
    after
      0 -> spin(secret)
    end
  end

  defp busy do
    pid = spawn(fn -> spin("secret-argument") end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  test "discovers a busy process without a PID and excludes sleeping frames" do
    pid = busy()
    parent = self()

    sleeper =
      spawn(fn ->
        send(parent, :ready)
        Process.sleep(:infinity)
      end)

    assert_receive :ready
    on_exit(fn -> Process.exit(sleeper, :kill) end)
    assert {:ok, json} = Tools.call("hot_spots", @args, @perms)
    refute json =~ "secret-argument"
    result = Jason.decode!(json)
    assert [first | _] = result["processes"]
    assert first["pid"] == inspect(pid)
    assert first["active_samples"] > 0

    refute Enum.any?(
             result["processes"],
             &(&1["pid"] == inspect(sleeper) and &1["active_samples"] > 0)
           )

    assert Enum.any?(result["top_own"], &(&1["function"] =~ "HotSpotsTest.spin/1"))
    refute Enum.any?(result["top_own"], &(&1["function"] =~ "Process.sleep"))
    assert result["coverage"]["selected"] <= 3
    assert result["coverage"]["compared"] <= 1500
    assert result["coverage"]["rounds"] > 0
    assert Enum.all?(result["top_stacks"], &(length(&1["frames"]) <= 8))
    assert result["statuses"]["active"] >= first["active_samples"]
  end

  test "recursive callers count once per stack, and own time belongs to the leaf" do
    caller = {__MODULE__, :spin, 1}
    leaf = {Enum, :map, 2}

    summary =
      HotSpots.summarize(
        %{stacks: %{[leaf, caller, caller] => 4, [caller] => 1}, statuses: %{gc: 3, waiting: 5}},
        2,
        10
      )

    assert [%{own_samples: 4, estimated_own_ms: 40} | _] = summary.top_own

    assert [%{inclusive_samples: 5, own_samples: 1, estimated_inclusive_ms: 50} | _] =
             summary.top_inclusive

    assert hd(summary.top_stacks).first_application_frame =~ "HotSpotsTest.spin/1"
    assert summary.statuses.gc == 3 and summary.statuses.waiting == 5
  end

  test "a selected process exiting during sampling leaves a partial profile" do
    pid = busy()
    Process.send_after(pid, :stop, 190)
    assert {:ok, json} = Tools.call("hot_spots", %{@args | "duration_ms" => 450})
    report = Jason.decode!(json)
    assert report["statuses"]["exited"] > 0

    assert Enum.any?(
             report["processes"],
             &(&1["pid"] == inspect(pid) and &1["active_samples"] > 0)
           )
  end

  test "members can discover and run passive sampling without a reason" do
    reader = {:member, %{write: false, read_data: false, intrusive: false}}
    assert Enum.any?(Tools.list_for(reader), &(&1.name == "hot_spots"))
    assert {:ok, _} = Tools.call("hot_spots", Map.delete(@args, "reason"), reader)
  end

  test "input is bounded and uses the shared inspection lock" do
    for changes <- [
          %{"pid" => inspect(self())},
          %{"limit" => 0},
          %{"limit" => 11},
          %{"reason" => " "},
          %{"duration_ms" => 3001},
          %{"duration_ms" => 49}
        ] do
      assert {:error, _} = Tools.call("hot_spots", Map.merge(@args, changes), @perms)
    end

    :global.trans(
      {CortexEx.RuntimeInspection, self()},
      fn ->
        assert {:error, "A runtime inspection is already running"} =
                 Tools.call("hot_spots", @args)
      end,
      [node()],
      0
    )
  end
end
