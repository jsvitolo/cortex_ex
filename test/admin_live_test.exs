defmodule CortexEx.AdminLiveTest do
  use ExUnit.Case

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias CortexEx.AdminLive
  alias CortexEx.Users
  alias CortexEx.Users.Store.Memory

  setup do
    Application.put_env(:cortex_ex, :store, Memory)
    Application.put_env(:cortex_ex, :admins, ["boss@empresa.com"])
    CortexEx.Audit.flush()
    Memory.reset()
    Users.Cache.clear()

    on_exit(fn ->
      Application.delete_env(:cortex_ex, :store)
      Application.delete_env(:cortex_ex, :admins)
      Users.Cache.clear()
    end)

    {:ok, socket} =
      AdminLive.mount(
        %{},
        %{"cortex_ex_admin_email" => "boss@empresa.com"},
        %Phoenix.LiveView.Socket{}
      )

    %{socket: socket}
  end

  test "admins add members with data access and toggle it", %{socket: socket} do
    {:noreply, socket} =
      AdminLive.handle_event(
        "add_user",
        %{"email" => "ana@empresa.com", "can_read_data" => "true"},
        socket
      )

    assert Users.get_permissions("ana@empresa.com") ==
             {:member, %{write: false, read_data: true, intrusive: false}}

    {:noreply, socket} =
      AdminLive.handle_event(
        "toggle_read_data",
        %{"email" => "ana@empresa.com", "to" => "false"},
        socket
      )

    assert Users.get_permissions("ana@empresa.com") ==
             {:member, %{write: false, read_data: false, intrusive: false}}

    {:noreply, socket} =
      AdminLive.handle_event(
        "toggle_intrusive",
        %{"email" => "ana@empresa.com", "to" => "true"},
        socket
      )

    assert {:member, %{intrusive: true, write: false}} = Users.get_permissions("ana@empresa.com")

    assert socket.assigns.error == nil
  end

  test "the table shows data access, and writers get it through write", %{socket: socket} do
    {:noreply, socket} =
      AdminLive.handle_event("add_user", %{"email" => "ana@empresa.com"}, socket)

    {:noreply, socket} =
      AdminLive.handle_event(
        "add_user",
        %{"email" => "bia@empresa.com", "can_write" => "true"},
        socket
      )

    html = rendered_to_string(AdminLive.render(socket.assigns))

    assert html =~ "Data"
    assert html =~ ~s(phx-click="toggle_read_data" phx-value-email="ana@empresa.com")
    refute html =~ ~s(phx-click="toggle_read_data" phx-value-email="bia@empresa.com")
    assert html =~ "via write"
  end
end
