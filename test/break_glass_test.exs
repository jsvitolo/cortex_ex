defmodule CortexEx.BreakGlassTest do
  use ExUnit.Case
  alias CortexEx.{AdminLive, Audit, BreakGlass, Users}
  alias CortexEx.MCP.Server
  alias CortexEx.Users.Store.Memory
  import CortexEx.AuthCase, only: [identity: 1]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  @actor "boss@empresa.com"
  @email "oncall@empresa.com"
  @grant %{
    "action" => "grant",
    "email" => @email,
    "permission" => "read_data",
    "incident" => "INC-42",
    "reason" => "Review logs",
    "ttl_minutes" => 15
  }
  @timeline %{"action" => "timeline"}

  setup do
    Application.put_env(:cortex_ex, :store, Memory)
    Application.put_env(:cortex_ex, :admins, [@actor])
    Audit.flush()
    Memory.reset()
    Users.Cache.clear()

    on_exit(fn ->
      Audit.flush()
      Application.delete_env(:cortex_ex, :store)
      Application.delete_env(:cortex_ex, :admins)
      Users.Cache.clear()
    end)

    {:ok, _} = Users.add_user(%{email: @email}, @actor)
    :ok
  end

  defp call(email, name, args) do
    req = %{
      "method" => "tools/call",
      "id" => 1,
      "params" => %{"name" => name, "arguments" => args}
    }

    Server.handle_request(req, if(email, do: identity(email)))["result"]
  end

  defp visible(email) do
    Server.handle_request(%{"method" => "tools/list", "id" => 1}, identity(email))["result"][
      "tools"
    ]
    |> Enum.map(& &1.name)
  end

  test "only identified admins can approve a single bounded permission for another member" do
    refute "break_glass" in visible(@email)
    assert "break_glass" in visible(@actor)
    assert call(nil, "break_glass", @grant)["isError"]
    assert call(@email, "break_glass", @grant)["isError"]

    assert {:error, :self_approval} =
             BreakGlass.manage(@actor, %{@grant | "email" => " BOSS@EMPRESA.COM "})

    for change <- [
          %{"ttl_minutes" => 0},
          %{"ttl_minutes" => 61},
          %{"ttl_minutes" => 1.5},
          %{"reason" => " "},
          %{"reason" => String.duplicate("x", 257)},
          %{"incident" => ""},
          %{"permission" => "write"},
          %{"permission" => "admin"},
          %{"approved_by" => @actor},
          %{"email" => "missing@empresa.com"}
        ] do
      assert {:error, _} = BreakGlass.manage(@actor, Map.merge(@grant, change))
    end

    assert {:ok, %{active: []}} = BreakGlass.manage(@actor, @timeline)
  end

  test "cached membership gets a scoped grant, audited use, immediate revocation and no stale cache" do
    refute "get_logs" in visible(@email)
    assert call(@email, "get_logs", %{})["isError"]
    result = call(@actor, "break_glass", @grant)
    refute result["isError"]
    grant = Jason.decode!(hd(result["content"])["text"])
    assert grant["approved_by"] == @actor
    assert {:error, :already_active} = BreakGlass.manage(@actor, @grant)
    assert "get_logs" in visible(@email)
    snapshot = Users.get_permissions(@email)
    assert {:ok, {:member, %{read_data: false}}} = Users.Cache.get(@email)
    refute call(@email, "get_logs", %{"tail" => 1})["isError"]
    assert call(@email, "force_gc", %{})["isError"]
    assert call(@email, "project_eval", %{"code" => "1"})["isError"]

    refute call(@actor, "break_glass", %{"action" => "revoke", "grant_id" => grant["id"]})[
             "isError"
           ]

    assert call(@email, "get_logs", %{})["isError"]
    refute "get_logs" in visible(@email)

    assert {:error, {:forbidden, :read_data}} =
             CortexEx.MCP.Tools.call("get_logs", %{}, snapshot, identity(@email))

    assert {:ok, %{events: events, active: []}} = BreakGlass.manage(@actor, @timeline)

    assert Enum.map(events, & &1.action) ==
             ~w(break_glass_revoked break_glass_used break_glass_granted)

    assert Enum.at(events, 1).tool_name == "get_logs"
    assert Enum.all?(events, &(&1.metadata.grant_id == grant["id"]))
  end

  test "expiration on a warm cache preserves permanent data access and a trace still needs its own reason" do
    {:ok, _} = Users.set_can_read_data(@email, true, @actor)
    {:ok, g} = BreakGlass.manage(@actor, %{@grant | "permission" => "intrusive"})
    assert DateTime.diff(g.expires_at, g.granted_at) == 900
    assert "force_gc" in visible(@email)
    args = %{"pid" => inspect(self())}
    assert call(@email, "force_gc", args)["isError"]
    refute call(@email, "force_gc", Map.put(args, "reason", "INC-42"))["isError"]

    Agent.update(Memory, fn state -> put_in(state.grants[g.id].expires_at, DateTime.utc_now()) end)

    refute "force_gc" in visible(@email)
    assert call(@email, "force_gc", Map.put(args, "reason", "INC-42"))["isError"]
    assert "get_logs" in visible(@email)

    assert {:error, :inactive} =
             BreakGlass.manage(@actor, %{"action" => "revoke", "grant_id" => g.id})
  end

  test "revoking one grant does not affect the other permission" do
    {:ok, read} = BreakGlass.manage(@actor, @grant)

    {:ok, trace} =
      BreakGlass.manage(@actor, %{@grant | "permission" => "intrusive", "ttl_minutes" => 60})

    assert DateTime.diff(trace.expires_at, trace.granted_at) == 3600

    assert {:member, %{read_data: true, intrusive: true, write: false}} =
             Users.get_permissions(@email)

    assert {:ok, _} = BreakGlass.manage(@actor, %{"action" => "revoke", "grant_id" => read.id})

    assert {:member, %{read_data: false, intrusive: true, write: false}} =
             Users.get_permissions(@email)

    assert {:ok, %{active: [^trace]}} = BreakGlass.manage(@actor, @timeline)
  end

  test "store outage and member deletion cannot resurrect a grant" do
    {:ok, _} = BreakGlass.manage(@actor, @grant)
    assert "get_logs" in visible(@email)
    Application.delete_env(:cortex_ex, :store)
    refute "get_logs" in visible(@email)
    assert call(@email, "get_logs", %{})["isError"]
    assert {:error, :store_unavailable} = BreakGlass.manage(@actor, @timeline)
    Application.put_env(:cortex_ex, :store, Memory)
    :ok = Users.remove_user(@email, @actor)
    {:ok, _} = Users.add_user(%{email: @email}, @actor)
    refute "get_logs" in visible(@email)
  end

  test "admin view binds actor to the session and rechecks role before every event" do
    admin = "other@empresa.com"
    {:ok, _} = Users.add_user(%{email: admin, role: "admin"}, @actor)

    {:ok, socket} =
      AdminLive.mount(%{}, %{"cortex_ex_admin_email" => admin}, %Phoenix.LiveView.Socket{})

    {:noreply, socket} =
      AdminLive.handle_event(
        "grant",
        Map.merge(@grant, %{"approved_by" => @actor, "ttl_minutes" => "15"}),
        socket
      )

    assert [%{approved_by: ^admin, id: id}] = socket.assigns.timeline.active
    assert rendered_to_string(AdminLive.render(socket.assigns)) =~ "INC-42"
    {:noreply, socket} = AdminLive.handle_event("revoke", %{"id" => to_string(id)}, socket)
    assert socket.assigns.timeline.active == []
    {:ok, _} = Users.set_role(admin, "member", @actor)

    {:noreply, socket} =
      AdminLive.handle_event("set_role", %{"email" => admin, "role" => "admin"}, socket)

    refute socket.assigns.authorized?
    refute Users.admin?(admin)
  end
end
