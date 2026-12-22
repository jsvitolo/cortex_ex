if System.get_env("CORTEX_TEST_POSTGRES_URL") do
  defmodule CortexEx.BreakGlassMigrationTest do
    use ExUnit.Case
    alias CortexEx.{Users, BreakGlass}

    alias CortexEx.BreakGlassRepo, as: Repo

    # A separate BEAM with its own permission cache and the same database.
    defp second_node(repo) do
      {:ok, peer, _} = :peer.start(%{connection: :standard_io, args: [~c"+S", ~c"2"]})
      on_exit(fn -> :peer.stop(peer) end)
      :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
      {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:cortex_ex])
      :ok = :peer.call(peer, Application, :put_env, [:cortex_ex, :repo, Repo])
      {:ok, _} = :peer.call(peer, Supervisor, :start_child, [CortexEx.Supervisor, repo])
      peer
    end

    defmodule Upgrade do
      use Ecto.Migration
      def up, do: CortexEx.Migration.up(version: 4, prefix: prefix())
      def down, do: CortexEx.Migration.down(version: 4, prefix: prefix())
    end

    test "Postgres serializes approvals, persists across restart, audits atomically and rolls back only grants" do
      prefix = "cx_grants_#{System.unique_integer([:positive])}"
      url = System.fetch_env!("CORTEX_TEST_POSTGRES_URL")
      repo = {Repo, url: url, log: false, parameters: [search_path: prefix]}
      start_supervised!(repo)
      Repo.query!("CREATE SCHEMA #{prefix}")
      actor = "ops@example.org"
      email = "engineer@example.org"
      opts = [prefix: prefix, log: false]
      Application.put_env(:cortex_ex, :repo, Repo)
      Application.put_env(:cortex_ex, :admins, [actor])

      try do
        :ok = Ecto.Migrator.up(Repo, 4, Upgrade, opts)
        {:ok, _} = Users.add_user(%{email: email, can_read_data: true}, actor)

        peer = second_node(repo)
        assert {:member, %{intrusive: false}} = :peer.call(peer, Users, :get_permissions, [email])

        grant = %{
          "action" => "grant",
          "email" => email,
          "permission" => "intrusive",
          "ttl_minutes" => 15,
          "incident" => "INC-42",
          "reason" => "Trace"
        }

        results =
          1..3
          |> Task.async_stream(fn _ -> BreakGlass.manage(actor, grant) end)
          |> Enum.map(fn {:ok, r} -> r end)

        assert [{:ok, g}] = Enum.filter(results, &match?({:ok, _}, &1))
        assert Enum.count(results, &(&1 == {:error, :already_active})) == 2
        assert {:member, %{intrusive: true}} = Users.get_permissions(email)
        assert {:member, %{intrusive: true}} = :peer.call(peer, Users, :get_permissions, [email])
        :ok = stop_supervised(Repo)
        assert {:member, %{intrusive: false, read_data: true}} = Users.get_permissions(email)
        start_supervised!(repo)
        Users.Cache.clear()
        assert {:member, %{intrusive: true}} = Users.get_permissions(email)

        Repo.query!(
          "ALTER TABLE cortex_ex_audit_log ADD CONSTRAINT reject_use CHECK (action != 'break_glass_used') NOT VALID"
        )

        assert {:error, :store_unavailable} =
                 Users.Store.Ecto.break_glass({:use, email, "intrusive", "trace_port"})

        Repo.query!("ALTER TABLE cortex_ex_audit_log DROP CONSTRAINT reject_use")

        assert {:ok, :authorized} =
                 Users.Store.Ecto.break_glass({:use, email, "intrusive", "trace_port"})

        assert {:ok, _} = BreakGlass.manage(actor, %{"action" => "revoke", "grant_id" => g.id})
        assert {:member, %{intrusive: false, read_data: true}} = Users.get_permissions(email)

        assert {:member, %{intrusive: false}} = :peer.call(peer, Users, :get_permissions, [email])

        assert {:ok, %{active: [], events: [_, _, _]}} =
                 BreakGlass.manage(actor, %{"action" => "timeline"})

        Repo.query!(
          "ALTER TABLE cortex_ex_audit_log ADD CONSTRAINT reject_grant CHECK (action != 'break_glass_granted') NOT VALID"
        )

        assert {:error, :store_unavailable} = BreakGlass.manage(actor, grant)
        assert Repo.query!("SELECT count(*) FROM cortex_ex_grants").rows == [[1]]
        :ok = Ecto.Migrator.down(Repo, 4, Upgrade, opts)

        assert Repo.query!("SELECT can_read_data,can_intrusive FROM cortex_ex_users").rows == [
                 [true, false]
               ]
      after
        Application.delete_env(:cortex_ex, :repo)
        Application.delete_env(:cortex_ex, :admins)
        Users.Cache.clear()
        Repo.query!("DROP SCHEMA #{prefix} CASCADE")
      end
    end
  end
end
