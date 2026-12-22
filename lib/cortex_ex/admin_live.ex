if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule CortexEx.AdminLive do
    @moduledoc false

    use Phoenix.LiveView

    alias CortexEx.{Users, BreakGlass}

    @impl true
    def mount(_params, session, socket) do
      actor = session["cortex_ex_admin_email"]

      socket =
        socket
        |> assign(
          actor: actor,
          authorized?: Users.admin?(actor),
          error: nil,
          users: [],
          timeline: nil
        )
        |> maybe_load_users()

      {:ok, socket}
    end

    @impl true
    def handle_event(event, params, socket) do
      if socket.assigns.authorized? and Users.admin?(socket.assigns.actor) do
        dispatch(event, params, socket)
      else
        {:noreply, assign(socket, authorized?: false, users: [], timeline: nil)}
      end
    end

    defp dispatch("grant", params, socket) do
      args =
        Map.take(params, ~w(email permission reason incident))
        |> Map.merge(%{"ttl_minutes" => integer(params["ttl_minutes"]), "action" => "grant"})

      BreakGlass.manage(socket.assigns.actor, args) |> handle_result(socket)
    end

    defp dispatch("revoke", params, socket) do
      BreakGlass.manage(socket.assigns.actor, %{
        "action" => "revoke",
        "grant_id" => integer(params["id"])
      })
      |> handle_result(socket)
    end

    defp dispatch("refresh_grants", _, socket), do: {:noreply, maybe_load_users(socket)}

    defp dispatch("add_user", params, socket) do
      attrs = %{
        email: params["email"],
        role: "member",
        can_intrusive: params["can_intrusive"] == "true",
        can_write: params["can_write"] == "true",
        can_read_data: params["can_read_data"] == "true",
        inserted_by: socket.assigns.actor
      }

      attrs
      |> Users.add_user(socket.assigns.actor)
      |> handle_result(socket)
    end

    defp dispatch("toggle_write", %{"email" => email, "to" => to}, socket) do
      email
      |> Users.set_can_write(to == "true", socket.assigns.actor)
      |> handle_result(socket)
    end

    defp dispatch("toggle_intrusive", %{"email" => email, "to" => to}, socket) do
      email
      |> Users.set_can_intrusive(to == "true", socket.assigns.actor)
      |> handle_result(socket)
    end

    defp dispatch("toggle_read_data", %{"email" => email, "to" => to}, socket) do
      email
      |> Users.set_can_read_data(to == "true", socket.assigns.actor)
      |> handle_result(socket)
    end

    defp dispatch("set_role", %{"email" => email, "role" => role}, socket) do
      email
      |> Users.set_role(role, socket.assigns.actor)
      |> handle_result(socket)
    end

    defp dispatch("remove_user", %{"email" => email}, socket) do
      email
      |> Users.remove_user(socket.assigns.actor)
      |> handle_result(socket)
    end

    defp integer(s) when is_binary(s) and byte_size(s) <= 19 do
      case Integer.parse(s) do
        {n, ""} -> n
        _ -> nil
      end
    end

    defp integer(_), do: nil

    defp handle_result(result, socket) do
      case result do
        {:error, reason} ->
          {:noreply, socket |> assign(error: format_error(reason)) |> maybe_load_users()}

        _ok ->
          {:noreply, socket |> assign(error: nil) |> maybe_load_users()}
      end
    end

    defp maybe_load_users(%{assigns: %{authorized?: true}} = socket) do
      timeline =
        case BreakGlass.manage(socket.assigns.actor, %{"action" => "timeline"}) do
          {:ok, value} -> value
          _ -> nil
        end

      assign(socket, users: Users.list_users(), timeline: timeline)
    end

    defp maybe_load_users(socket), do: socket

    defp format_error(:no_store_configured),
      do: "No store configured — set `config :cortex_ex, repo: MyApp.Repo` and run the migration."

    defp format_error(:config_admin_immutable),
      do: "Config-bootstrapped admins can only be changed in config."

    defp format_error(:already_active),
      do: "Revoke the active grant before granting this permission again."

    defp format_error(:invalid_grant),
      do: "Enter a member, permission, incident, reason and duration from 1 to 60 minutes."

    defp format_error(:member_required), do: "Select an existing member."
    defp format_error(:self_approval), do: "You cannot approve your own request."
    defp format_error(:inactive), do: "This grant has expired or was already revoked."
    defp format_error(:store_unavailable), do: "Temporary access storage is unavailable."

    defp format_error(reason), do: "Operation failed: #{inspect(reason)}"

    @impl true
    def render(assigns) do
      ~H"""
      <div style="max-width: 780px; margin: 2rem auto; font-family: system-ui, sans-serif;">
        <h1 style="font-size: 1.4rem;">CortexEx — Access Control</h1>

        <%= if not @authorized? do %>
          <p style="padding: 1rem; background: #fef2f2; color: #b91c1c; border-radius: 6px;">
            Access denied. Your email (<code><%= @actor || "unknown" %></code>) is not a CortexEx admin.
          </p>
        <% else %>
          <%= if @error do %>
            <p style="padding: 0.75rem; background: #fef2f2; color: #b91c1c; border-radius: 6px;">
              <%= @error %>
            </p>
          <% end %>

          <form phx-submit="add_user" style="display: flex; gap: 0.5rem; margin: 1rem 0; align-items: center;">
            <input
              type="email"
              name="email"
              placeholder="email@empresa.com"
              required
              style="flex: 1; padding: 0.5rem; border: 1px solid #d1d5db; border-radius: 6px;"
            />
            <label
              style="display: flex; gap: 0.25rem; align-items: center;"
              title="Tools that return application data: state, ETS rows, request params, SQL, logs and errors"
            >
              <input type="checkbox" name="can_read_data" value="true" /> data
            </label>
            <label style="display: flex; gap: 0.25rem; align-items: center;">
              <input type="checkbox" name="can_write" value="true" /> write
            </label>
            <label style="display: flex; gap: 0.25rem; align-items: center;">
              <input type="checkbox" name="can_intrusive" value="true" /> intrusive
            </label>
            <button style="padding: 0.5rem 1rem; background: #4f46e5; color: white; border: 0; border-radius: 6px; cursor: pointer;">
              Add
            </button>
          </form>

          <table style="width: 100%; border-collapse: collapse;">
            <thead>
              <tr style="text-align: left; border-bottom: 2px solid #e5e7eb;">
                <th style="padding: 0.5rem;">Email</th>
                <th style="padding: 0.5rem;">Role</th>
                <th
                  style="padding: 0.5rem;"
                  title="Tools that return application data: state, ETS rows, request params, SQL, logs and errors"
                >
                  Data
                </th>
                <th style="padding: 0.5rem;">Write</th>
                <th style="padding: 0.5rem;">Intrusive</th>
                <th style="padding: 0.5rem;"></th>
              </tr>
            </thead>
            <tbody>
              <%= for user <- @users do %>
                <tr style="border-bottom: 1px solid #f3f4f6;">
                  <td style="padding: 0.5rem;"><%= user.email %></td>
                  <td style="padding: 0.5rem;">
                    <%= user.role %>
                    <%= if user.source == :config do %>
                      <span style="font-size: 0.75rem; background: #eef2ff; color: #4f46e5; padding: 0.1rem 0.4rem; border-radius: 4px;">
                        config
                      </span>
                    <% end %>
                  </td>
                  <td style="padding: 0.5rem;">
                    <%= cond do %>
                      <% user.role == "admin" -> %>
                        —
                      <% user.can_write -> %>
                        <span
                          style="color: #6b7280; font-size: 0.85rem;"
                          title="Write access includes data access: project_eval can read anything."
                        >
                          via write
                        </span>
                      <% true -> %>
                        <button
                          phx-click="toggle_read_data"
                          phx-value-email={user.email}
                          phx-value-to={to_string(not Map.get(user, :can_read_data, false))}
                          style="cursor: pointer; border: 1px solid #d1d5db; border-radius: 6px; padding: 0.2rem 0.6rem; background: white;"
                        >
                          <%= if Map.get(user, :can_read_data, false), do: "on", else: "off" %>
                        </button>
                    <% end %>
                  </td>
                  <td style="padding: 0.5rem;">
                    <%= if user.role == "admin" do %>
                      —
                    <% else %>
                      <button
                        phx-click="toggle_write"
                        phx-value-email={user.email}
                        phx-value-to={to_string(not user.can_write)}
                        style="cursor: pointer; border: 1px solid #d1d5db; border-radius: 6px; padding: 0.2rem 0.6rem; background: white;"
                      >
                        <%= if user.can_write, do: "on", else: "off" %>
                      </button>
                    <% end %>
                  </td>
                  <td style="padding: 0.5rem;">
                    <%= if user.role == "admin" do %>
                      —
                    <% else %>
                      <button
                        phx-click="toggle_intrusive"
                        phx-value-email={user.email}
                        phx-value-to={to_string(not user.can_intrusive)}
                        style="cursor: pointer; border: 1px solid #d1d5db; border-radius: 6px; padding: 0.2rem 0.6rem; background: white;"
                      >
                        <%= if user.can_intrusive, do: "on", else: "off" %>
                      </button>
                    <% end %>
                  </td>
                  <td style="padding: 0.5rem; text-align: right;">
                    <%= if user.source != :config do %>
                      <%= if user.role == "admin" do %>
                        <button
                          phx-click="set_role"
                          phx-value-email={user.email}
                          phx-value-role="member"
                          style="cursor: pointer; border: 0; background: none; color: #4f46e5;"
                        >
                          demote
                        </button>
                      <% else %>
                        <button
                          phx-click="set_role"
                          phx-value-email={user.email}
                          phx-value-role="admin"
                          style="cursor: pointer; border: 0; background: none; color: #4f46e5;"
                        >
                          promote
                        </button>
                      <% end %>
                      <button
                        phx-click="remove_user"
                        phx-value-email={user.email}
                        data-confirm={"Remove #{user.email}?"}
                        style="cursor: pointer; border: 0; background: none; color: #b91c1c;"
                      >
                        remove
                      </button>
                    <% end %>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>

          <section style="margin-top: 2rem; border-top: 1px solid #ddd;">
            <h2>Emergency access</h2>
            <%= if @timeline do %>
              <p>Grant one permission for up to 60 minutes. Permanent permissions stay unchanged.
                Incident and reason appear in the audit log. Omit secrets.</p>
              <form phx-submit="grant" style="display: flex; flex-wrap: wrap; gap: 0.75rem;">
                <label>Member
                  <select name="email" required>
                    <option value="">Select a member</option>
                    <option :for={u <- @users} :if={u.role == "member"} value={u.email}><%= u.email %></option>
                  </select>
                </label>
                <label>Permission
                  <select name="permission">
                    <option value="read_data">Read data</option>
                    <option value="intrusive">Intrusive inspection</option>
                  </select>
                </label>
                <label>Minutes <input type="number" name="ttl_minutes" min="1" max="60" value="15" required /></label>
                <label>Incident <input name="incident" maxlength="64" required /></label>
                <label>Reason <input name="reason" maxlength="256" required /></label>
                <button type="submit">Grant temporary access</button>
              </form>
              <h3>Active grants <button phx-click="refresh_grants">Refresh</button></h3>
              <p>As of <%= @timeline.as_of %></p>
              <p :if={@timeline.active == []}>No active grants.</p>
              <p :for={g <- @timeline.active}>
                <strong><%= g.email %></strong> · <%= g.permission %> until <%= g.expires_at %>
                · <%= g.incident %> · approved by <%= g.approved_by %>
                <button phx-click="revoke" phx-value-id={g.id}>Revoke</button>
              </p>
              <details>
                <summary>Recent emergency access events</summary>
                <ol>
                  <li :for={event <- @timeline.events}>
                    <%= event.inserted_at %> · <%= event.actor_email %> · <%= event.action %> <%= event.tool_name %>
                    · <%= event.metadata[:email] || event.metadata["email"] %>
                    · <%= event.metadata[:permission] || event.metadata["permission"] %>
                    · <%= event.metadata[:incident] || event.metadata["incident"] %>
                    · <%= event.metadata[:reason] || event.metadata["reason"] %>
                    · expires <%= event.metadata[:expires_at] || event.metadata["expires_at"] %>
                  </li>
                </ol>
              </details>
            <% else %>
              <p>Temporary access unavailable. Check the user store and migration version 4.</p>
            <% end %>
          </section>
        <% end %>
      </div>
      """
    end
  end
end
