defmodule CortexEx.TelemetryHandlersTest do
  use ExUnit.Case
  import ExUnit.CaptureLog
  alias CortexEx.MCP.Tools
  alias CortexEx.Diagnostics.Cache
  alias CortexEx.RuntimeInspection.HandlerWatch
  @reader {:member, %{write: false, read_data: false, intrusive: false}}
  @intrusive {:member, %{write: false, read_data: false, intrusive: true}}
  @event [:cx_test, :observed]
  @other [:cx_test, :sibling]
  @args %{"event" => ["cx_test", "observed"]}
  @watch Map.merge(@args, %{"duration_ms" => 450, "reason" => "INC-43"})

  def slow(_, _, _, _) do
    Process.sleep(180)
    :ok
  end

  def fail(_, _, _, _), do: raise("secret-reason")
  def good(_, _, _, _), do: :ok

  setup do
    Cache.clear()
    on_exit(fn -> Cache.clear() end)
  end

  defp register(events, fun) do
    id = {"secret-id", make_ref()}
    :ok = :telemetry.attach_many(id, events, fun, %{token: "secret-token"})
    on_exit(fn -> :telemetry.detach(id) end)
    id
  end

  defp inventory(args \\ @args) do
    assert {:ok, json} = Tools.call("telemetry_handlers", args, @reader)
    refute json =~ "secret"
    Jason.decode!(json)
  end

  defp observers do
    :telemetry.list_handlers([:telemetry, :handler, :failure])
    |> Enum.filter(&match?(%{id: {HandlerWatch, _}}, &1))
  end

  defp await_observer(n \\ 100)
  defp await_observer(0), do: flunk("observer not attached")

  defp await_observer(n) do
    case observers() do
      [] ->
        Process.sleep(3)
        await_observer(n - 1)

      [observer] ->
        observer
    end
  end

  test "exact event grouping, shared functions and missing exports" do
    register([@event, @other], &__MODULE__.good/4)
    assert %{"duplicate_groups" => 0, "registrations" => 1} = inventory()
    register([@event], &__MODULE__.good/4)
    register([@event], Function.capture(__MODULE__, :missing_export, 4))

    assert %{
             "duplicate_groups" => 1,
             "missing_functions" => 1,
             "registrations" => 3,
             "handlers" => [
               %{"status" => "missing"},
               %{"registrations" => 2, "possible_duplicate" => true}
             ]
           } = inventory()

    assert inventory(Map.put(@args, "limit", 1))["omitted_groups"] == 1
    assert inventory(%{"event" => ["cx_test", "sibling"]})["duplicate_groups"] == 0
    assert inventory(%{"event" => ["cx_test"]})["registrations"] == 0
    assert {:ok, json} = Tools.call("diagnose", %{"quick" => true, "limit" => 50}, @reader)
    report = Jason.decode!(json)
    assert report["telemetry_handlers"]["duplicate_groups"] >= 1

    for kind <- ["telemetry_missing_function", "telemetry_duplicate_handler"] do
      assert Enum.any?(report["findings"], &(&1["type"] == kind))
    end

    refute json =~ "secret-token"
  end

  test "unknown event names never create atoms, and read access cannot attach observers" do
    segment = "cx_new_atom_#{System.unique_integer([:positive])}"

    for args <- [
          %{"event" => [segment]},
          %{"event" => nil},
          %{"event" => []},
          %{"limit" => 101},
          %{"watch" => true}
        ] do
      assert {:error, _} = Tools.call("telemetry_handlers", args, @reader)
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom(segment) end

    assert {:error, {:forbidden, :intrusive}} =
             Tools.call("telemetry_handlers_watch", @watch, @reader)

    for changes <- [
          %{"reason" => " "},
          %{"duration_ms" => 3001},
          %{"event" => []},
          %{"pid" => "all"}
        ] do
      assert {:error, _} =
               Tools.call("telemetry_handlers_watch", Map.merge(@watch, changes), @intrusive)
    end

    assert [] == observers()
  end

  test "watch detects slow callbacks and failure removals without exposing payloads" do
    register([@event, @other], &__MODULE__.slow/4)
    register([@event], &__MODULE__.fail/4)
    register([@other], &__MODULE__.fail/4)
    task = Task.async(fn -> Tools.call("telemetry_handlers_watch", @watch, @intrusive) end)
    await_observer()

    assert {:error, "A runtime inspection is already running"} =
             Tools.call("telemetry_handlers_watch", @watch, @intrusive)

    capture_log(fn ->
      :telemetry.execute(@event, %{}, %{payload: "secret-data"})

      :telemetry.execute([:telemetry, :handler, :failure], %{}, %{
        event_name: @other,
        kind: :error
      })
    end)

    assert {:ok, json} = Task.await(task)
    refute json =~ "secret"
    result = Jason.decode!(json)
    assert result["failures"]["error"] == 1
    assert result["before"]["registrations"] == 2
    assert result["after"]["registrations"] == 1
    assert [removed] = result["removed"]
    assert removed["function"] =~ "fail/4"
    assert [slow] = result["activity"]
    assert slow["function"] =~ "slow/4"
    assert slow["longest_streak_ms"] >= 40
    assert slow["shared_across_events"]
    assert [] == observers()
    assert inventory()["registrations"] == 1
  end

  test "owner removes the observer on worker death" do
    register([@event], &__MODULE__.good/4)
    worker = spawn(fn -> HandlerWatch.run(@event, 3000) end)
    await_observer()
    Process.exit(worker, :kill)
    for _ <- 1..100, observers() != [], do: Process.sleep(3)
    assert observers() == []
    assert inventory()["registrations"] == 1
  end
end
