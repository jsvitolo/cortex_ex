defmodule CortexEx.BreakGlass do
  @moduledoc false
  alias CortexEx.Users
  alias CortexEx.Users.Store

  @permissions ~w(read_data intrusive)
  @actions ~w(break_glass_granted break_glass_revoked break_glass_used)
  def actions, do: @actions

  def manage(actor, args) when is_binary(actor) and is_map(args) do
    actor = String.downcase(String.trim(actor))

    with true <- Users.admin?(actor),
         {:ok, command} <- validate(args, actor) do
      request(command)
    else
      false -> {:error, :admin_required}
      error -> error
    end
  end

  def manage(_, _), do: {:error, :admin_required}

  defp validate(%{"action" => "timeline"} = args, _) when map_size(args) == 1,
    do: {:ok, :timeline}

  defp validate(%{"action" => "revoke", "grant_id" => id} = args, actor)
       when map_size(args) == 2 and is_integer(id) and id > 0 and id <= 9_223_372_036_854_775_807,
       do: {:ok, {:revoke, id, actor}}

  defp validate(
         %{
           "action" => "grant",
           "email" => email,
           "permission" => permission,
           "ttl_minutes" => ttl,
           "incident" => incident,
           "reason" => reason
         } = args,
         actor
       )
       when map_size(args) == 6 and permission in @permissions and ttl in 1..60 and
              is_binary(email) and is_binary(incident) and is_binary(reason) do
    email = email |> String.trim() |> String.downcase()
    reason = String.trim(reason)
    incident = String.trim(incident)

    cond do
      email == actor ->
        {:error, :self_approval}

      email in Users.config_admins() ->
        {:error, :member_required}

      not String.contains?(email, "@") or byte_size(email) > 255 or
        String.length(reason) not in 1..256 or String.length(incident) not in 1..64 ->
        {:error, :invalid_grant}

      true ->
        {:ok,
         {:grant,
          %{
            email: email,
            permission: permission,
            reason: reason,
            incident: incident,
            approved_by: actor
          }, ttl}}
    end
  end

  defp validate(_, _), do: {:error, :invalid_grant}

  # Never cache temporary flags. Discovery and dispatch both check the store.
  def effective(email, {:member, flags} = base) do
    case request({:active, email}) do
      {:ok, grants} ->
        effective =
          Enum.reduce(grants, flags, fn
            %{permission: "intrusive"}, acc -> %{acc | intrusive: true}
            %{permission: "read_data"}, acc -> %{acc | read_data: true}
            _, acc -> acc
          end)

        if effective == flags, do: base, else: {:member, Map.put(effective, :permanent, flags)}

      _ ->
        base
    end
  end

  def effective(_, base), do: base

  def authorize({:member, _}, %CortexEx.Identity{email: email}, access, name)
      when access in [:intrusive, :read_data] do
    request({:use, String.downcase(email), to_string(access), name}) == {:ok, :authorized}
  end

  def authorize(_, _, _, _), do: false

  defp request(command) do
    store = Store.impl()

    if store && Code.ensure_loaded?(store) && function_exported?(store, :break_glass, 1),
      do: store.break_glass(command),
      else: {:error, :store_unavailable}
  catch
    _, _ -> {:error, :store_unavailable}
  end

  def active?(grant, now),
    do:
      is_nil(grant.revoked_at) and DateTime.compare(grant.expires_at, now) == :gt and
        DateTime.compare(grant.granted_at, now) != :gt

  def new(attrs, ttl, now) do
    Map.merge(attrs, %{
      granted_at: now,
      expires_at: DateTime.add(now, ttl * 60, :second),
      revoked_at: nil,
      revoked_by: nil
    })
  end

  def entry(grant, action, actor, now, tool \\ nil) do
    %{
      actor_email: actor,
      action: "break_glass_" <> action,
      tool_name: tool,
      args: %{},
      result_status: "ok",
      inserted_at: now,
      metadata: %{
        grant_id: grant.id,
        email: grant.email,
        permission: grant.permission,
        incident: grant.incident,
        approved_by: grant.approved_by,
        expires_at: DateTime.to_iso8601(grant.expires_at),
        reason: grant.reason
      }
    }
  end

  def timeline(grants, events, now) do
    %{
      active: Enum.filter(grants, &active?(&1, now)),
      as_of: now,
      events:
        Enum.map(
          events,
          &Map.take(&1, [:inserted_at, :actor_email, :action, :tool_name, :metadata])
        )
    }
  end
end
