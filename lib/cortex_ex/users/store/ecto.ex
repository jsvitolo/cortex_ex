if Code.ensure_loaded?(Ecto.Schema) do
  defmodule CortexEx.Users.Store.Ecto do
    @moduledoc false

    @behaviour CortexEx.Users.Store

    import Ecto.Query, only: [from: 2]

    alias CortexEx.Audit.Entry
    alias CortexEx.Users.{User, Grant}
    alias CortexEx.BreakGlass

    @impl true
    def list_users do
      users = repo!().all(from(u in User, order_by: u.email))
      {:ok, Enum.map(users, &to_map/1)}
    rescue
      e -> store_error(e)
    end

    @impl true
    def get_user(email) do
      case repo!().get_by(User, email: email) do
        nil -> {:ok, nil}
        user -> {:ok, to_map(user)}
      end
    rescue
      e -> store_error(e)
    end

    @impl true
    def insert_user(attrs) do
      case repo!().insert(User.changeset(%User{}, attrs)) do
        {:ok, user} -> {:ok, to_map(user)}
        {:error, changeset} -> {:error, changeset_errors(changeset)}
      end
    rescue
      e -> store_error(e)
    end

    @impl true
    def update_user(email, attrs) do
      case repo!().get_by(User, email: email) do
        nil ->
          {:error, :not_found}

        user ->
          case repo!().update(User.changeset(user, attrs)) do
            {:ok, user} -> {:ok, to_map(user)}
            {:error, changeset} -> {:error, changeset_errors(changeset)}
          end
      end
    rescue
      e -> store_error(e)
    end

    @impl true
    def delete_user(email) do
      case repo!().get_by(User, email: email) do
        nil -> {:error, :not_found}
        user -> repo!().delete(user) |> then(fn _ -> :ok end)
      end
    rescue
      e -> store_error(e)
    end

    @impl true
    def insert_audit(entry) do
      repo!().insert_all(Entry, [entry])
      :ok
    rescue
      e -> store_error(e)
    end

    @impl true
    def insert_audit_batch(entries) do
      repo!().insert_all(Entry, entries)
      :ok
    rescue
      e -> store_error(e)
    end

    @impl true
    def break_glass({:active, email}) do
      {:ok, repo!().all(active(email, now()))}
    rescue
      _ -> {:error, :store_unavailable}
    end

    def break_glass(command) do
      repo!().transaction(fn -> execute(command) end)
    rescue
      _ -> {:error, :store_unavailable}
    end

    # Use one clock across nodes even when application clocks drift.
    defp now do
      if repo!().__adapter__() == Ecto.Adapters.Postgres do
        %{rows: [[timestamp]]} = repo!().query!("SELECT clock_timestamp()")
        timestamp
      else
        DateTime.utc_now()
      end
    end

    defp active(email, now) do
      from(g in Grant,
        where:
          g.email == ^email and is_nil(g.revoked_at) and g.granted_at <= ^now and
            g.expires_at > ^now
      )
    end

    defp execute(:timeline) do
      now = now()
      actions = BreakGlass.actions()

      grants =
        repo!().all(
          from(g in Grant,
            where: is_nil(g.revoked_at) and g.expires_at > ^now,
            order_by: g.expires_at
          )
        )

      events =
        repo!().all(
          from(e in Entry, where: e.action in ^actions, order_by: [desc: e.id], limit: 50)
        )

      BreakGlass.timeline(Enum.map(grants, &Grant.public/1), events, now)
    end

    defp execute({:grant, attrs, ttl}) do
      # Serialize concurrent approvals for the same user, including the first.
      user = repo!().one(from(u in User, where: u.email == ^attrs.email, lock: "FOR UPDATE"))
      unless match?(%{role: "member"}, user), do: repo!().rollback(:member_required)
      now = now()

      if repo!().exists?(
           from(g in active(attrs.email, now), where: g.permission == ^attrs.permission)
         ),
         do: repo!().rollback(:already_active)

      g = repo!().insert!(struct!(Grant, BreakGlass.new(attrs, ttl, now)))
      repo!().insert_all(Entry, [BreakGlass.entry(g, "granted", attrs.approved_by, now)])
      Grant.public(g)
    end

    defp execute({:revoke, id, actor}) do
      grant = repo!().one(from(g in Grant, where: g.id == ^id, lock: "FOR UPDATE"))
      now = now()
      unless grant && BreakGlass.active?(grant, now), do: repo!().rollback(:inactive)
      g = repo!().update!(Ecto.Changeset.change(grant, revoked_by: actor, revoked_at: now))
      repo!().insert_all(Entry, [BreakGlass.entry(g, "revoked", actor, now)])
      Grant.public(g)
    end

    defp execute({:use, email, permission, tool}) do
      g =
        repo!().one(
          from(g in active(email, now()),
            where: g.permission == ^permission,
            lock: "FOR UPDATE"
          )
        )

      now = now()
      unless g && BreakGlass.active?(g, now), do: repo!().rollback(:inactive)
      repo!().insert_all(Entry, [BreakGlass.entry(g, "used", email, now, tool)])
      :authorized
    end

    defp repo! do
      Application.get_env(:cortex_ex, :repo) ||
        raise "CortexEx: no :repo configured — set `config :cortex_ex, repo: MyApp.Repo`"
    end

    defp to_map(%User{} = user) do
      %{
        email: user.email,
        role: user.role,
        can_write: user.can_write,
        can_read_data: user.can_read_data,
        can_intrusive: user.can_intrusive,
        inserted_by: user.inserted_by,
        inserted_at: user.inserted_at
      }
    end

    defp changeset_errors(changeset) do
      Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
    end

    defp store_error(exception) do
      {:error, {:store_unavailable, Exception.message(exception)}}
    end
  end
end
