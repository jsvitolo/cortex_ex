defmodule CortexEx.LiveViewDiagnoseTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  alias CortexEx.TelemetryTracker
  @reader {:member, %{write: false, read_data: false}}
  @data {:member, %{write: false, read_data: true}}

  defmodule OrdersLive do
    use Phoenix.LiveView, log: false
    def render(assigns), do: ~H"<div>Orders</div>"
  end

  defmodule OtherLive do
    use Phoenix.LiveView, log: false
    def render(assigns), do: ~H"<div>Other</div>"
  end

  defmodule Channel do
    use GenServer
    def start_link(view), do: GenServer.start_link(__MODULE__, view)

    def init(view) do
      Process.put(:"$initial_call", {view, :mount, 3})
      Process.put(:"$process_label", {Phoenix.LiveView, view, "secret-topic"})
      Process.put(:"$phx_transport_pid", self())
      assigns = %{"secret-key" => "secret-value", items: [], fixed: "secret", __changed__: %{}}

      {:ok,
       %{socket: %Phoenix.LiveView.Socket{view: view, transport_pid: self(), assigns: assigns}}}
    end

    def handle_call({:sample, n, ms}, _, state) do
      state = put_in(state.socket.assigns.items, Enum.to_list(1..n//1))

      :telemetry.execute(
        [:phoenix, :live_view, :handle_event, :stop],
        %{duration: System.convert_time_unit(ms, :millisecond, :native), hidden: "secret"},
        %{socket: state.socket, event: "secret-event", params: %{"password" => "secret"}}
      )

      {:reply, :ok, state}
    end

    def handle_info({:block, caller}, state) do
      send(caller, :blocked)
      receive do: (:release -> {:noreply, state})
    end

    def handle_info(:grow, state) do
      Process.send_after(self(), :grow, 10)
      {:noreply, update_in(state.socket.assigns.items, &["secret" | &1])}
    end
  end

  setup do
    TelemetryTracker.clear()
    on_exit(&TelemetryTracker.clear/0)
    :ok
  end

  defp channel(view) do
    start_supervised!({Channel, view}, id: make_ref())
  end

  defp report(args, auth \\ @reader) do
    assert {:ok, json} = Tools.call("liveview_diagnose", args, auth)
    refute json =~ "secret"
    Jason.decode!(json)
  end

  test "groups mounted channels without reading state and ranks timed callbacks" do
    first = channel(OrdersLive)
    second = channel(OrdersLive)
    other = channel(OtherLive)
    GenServer.call(first, {:sample, 0, 10})
    GenServer.call(first, {:sample, 25_000, 300})
    GenServer.call(second, {:sample, 0, 20})
    GenServer.call(other, {:sample, 0, 5})
    result = report(%{})
    name = inspect(OrdersLive)
    orders = Enum.find(result["views"], &(&1["view"] == name))
    assert orders["count"] == 2
    assert orders["growing"] >= 1

    assert [
             %{
               "view" => ^name,
               "callback" => "handle_event",
               "count" => 3,
               "p95_ms" => 300.0
             }
             | _
           ] = result["callbacks"]

    assert result["coverage"]["telemetry_attached"]

    assert [%{"callback_samples" => 2, "memory_delta_bytes" => delta}] =
             report(%{"pid" => inspect(first)})["processes"]

    assert delta > 0
    assert [%{"count" => 1}] = report(%{"pid" => inspect(second)})["callbacks"]
    refute inspect(TelemetryTracker.get_metrics("phoenix.live_view")) =~ "secret"
    assert {:ok, json} = Tools.call("live_views", %{}, @reader)

    assert Enum.any?(
             Jason.decode!(json),
             &(&1["pid"] == inspect(first) and &1["module"] == name)
           )

    refute json =~ "secret"
  end

  test "only a data reader can compare assign sizes and no values or dynamic keys escape" do
    pid = channel(OrdersLive)
    args = %{"pid" => inspect(pid), "assign_sizes" => true, "compare_ms" => 100}
    assert {:error, {:forbidden, :read_data}} = Tools.call("liveview_diagnose", args, @reader)

    for {auth, expected} <- [{@reader, false}, {@data, true}] do
      tool = Enum.find(Tools.list_for(auth), &(&1.name == "liveview_diagnose"))
      assert Map.has_key?(tool.inputSchema.properties, :assign_sizes) == expected
    end

    refute Map.has_key?(report(%{"pid" => inspect(pid)}, @data), "assign_sizes")
    send(pid, :grow)
    sizes = report(args, @data)["assign_sizes"]
    assert sizes["delta_bytes"] > 0
    assert sizes["count"] == 3
    rows = Map.new(sizes["largest"], &{&1["key"], &1["delta_bytes"]})
    assert rows["items"] > 0
    assert rows["fixed"] == 0
    stable = channel(OrdersLive)
    assert report(%{args | "pid" => inspect(stable)}, @data)["assign_sizes"]["delta_bytes"] == 0
  end

  test "invalid options and unrelated processes cannot trigger state inspection" do
    for args <- [
          [],
          %{"assign_sizes" => true},
          %{"pid" => inspect(self()), "assign_sizes" => true},
          %{"limit" => 0},
          %{"window_seconds" => 3601},
          %{"compare_ms" => 100},
          %{"assign_sizes" => 1},
          %{"raw" => true}
        ] do
      assert {:error, _} = Tools.call("liveview_diagnose", args, @data)
    end

    assert {:error, _} = Tools.call("live_view_assigns", %{"pid" => inspect(self())}, @data)
  end

  test "passive inspection works for a blocked view and explicit inspection times out" do
    pid = channel(OrdersLive)
    send(pid, {:block, self()})
    assert_receive :blocked

    try do
      assert [%{"memory_delta_bytes" => nil}] = report(%{"pid" => inspect(pid)})["processes"]

      assert {:error, _} =
               Tools.call(
                 "liveview_diagnose",
                 %{"pid" => inspect(pid), "assign_sizes" => true},
                 @data
               )
    after
      send(pid, :release)
    end
  end
end
