defmodule CortexEx.MigrationEngineTest do
  use ExUnit.Case
  alias CortexEx.Migration

  test "release version and invalid bounds do not require a database" do
    assert Migration.current_version() == 5
    assert_raise ArgumentError, fn -> Migration.down(verison: 4) end
    assert_raise ArgumentError, fn -> Migration.up(version: 2, version: 3) end

    for value <- [nil, 0, -1, 6, 1.5, "2"] do
      assert_raise ArgumentError, fn -> Migration.up(version: value) end
      assert_raise ArgumentError, fn -> Migration.down(version: value) end
    end
  end
end

if System.get_env("CORTEX_TEST_POSTGRES_URL") do
  defmodule CortexEx.MigrationPostgresTest do
    use ExUnit.Case
    alias CortexEx.Migration

    defmodule Repo do
      use Ecto.Repo, otp_app: :cortex_ex, adapter: Ecto.Adapters.Postgres
    end

    defmodule Install do
      use Ecto.Migration

      def up do
        :ok = Migration.up()
        5 = Migration.migrated_version()
      end

      def down, do: Migration.down()
    end

    defmodule Legacy do
      use Ecto.Migration

      def up do
        CortexEx.Migrations.V01.up(prefix: prefix())
        CortexEx.Migrations.V02.up(prefix: prefix())
      end
    end

    defmodule V5 do
      use Ecto.Migration
      def up, do: Migration.up(version: 5)
      def down, do: Migration.down(version: 5)
    end

    defmodule V4 do
      use Ecto.Migration
      def up, do: Migration.up(version: 4)
      def down, do: Migration.down(version: 4)
    end

    defmodule V3 do
      use Ecto.Migration
      def up, do: Migration.up(version: 3)
    end

    defmodule Partial do
      use Ecto.Migration

      def up do
        Migration.up(version: 1)
        1 = Migration.migrated_version()
        Migration.up(version: 3)
        3 = Migration.migrated_version()
        Migration.up(version: 2)
      end

      def down, do: Migration.down(version: 2)
    end

    defmodule Fail do
      use Ecto.Migration

      def up do
        Migration.up()
        raise "failure after marker"
      end
    end

    setup do
      schema = "cx_engine_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Repo,
         url: System.fetch_env!("CORTEX_TEST_POSTGRES_URL"),
         log: false,
         telemetry_prefix: [:cortex_engine_test],
         parameters: [search_path: schema]}
      )

      Repo.query!("CREATE SCHEMA #{schema}")
      # ExUnit stops the supervised repo before on_exit.
      on_exit(fn ->
        {:ok, conn} =
          Repo.start_link(url: System.fetch_env!("CORTEX_TEST_POSTGRES_URL"), log: false)

        Repo.query!("DROP SCHEMA #{schema} CASCADE")
        Supervisor.stop(conn)
      end)

      %{schema: schema, opts: [prefix: schema, log: false]}
    end

    defp version, do: Migration.migrated_version(repo: Repo)

    defp comment do
      [[value]] =
        Repo.query!("SELECT obj_description('cortex_ex_users'::regclass, 'pg_class')").rows

      value
    end

    def track_ddl(_, _, %{query: sql}, owner) do
      if Regex.match?(~r/^(CREATE|DROP|ALTER|COMMENT).*cortex_ex_/is, sql) do
        send(owner, {:ddl, sql})
      end
    end

    test "only pending versions issue DDL and rerunning the same target is a no-op", %{opts: opts} do
      :ok = Ecto.Migrator.up(Repo, 2, Legacy, opts)
      id = make_ref()
      :ok = :telemetry.attach(id, [:cortex_engine_test, :query], &__MODULE__.track_ddl/4, self())

      try do
        :ok = Ecto.Migrator.up(Repo, 3, V3, opts)
        assert_received {:ddl, alter}
        assert alter =~ "can_intrusive"
        assert_received {:ddl, marker}
        assert marker =~ "COMMENT ON TABLE"
        refute_received {:ddl, _}

        :ok = Ecto.Migrator.up(Repo, 4, V4, opts)
        assert_received {:ddl, grants}
        assert grants =~ "cortex_ex_grants"
        assert_received {:ddl, index}
        assert index =~ "INDEX"
        assert_received {:ddl, _marker}
        refute_received {:ddl, _}

        :ok = Ecto.Migrator.up(Repo, 5, V4, opts)
        refute_received {:ddl, _}
      after
        :telemetry.detach(id)
      end
    end

    test "schema-local version, install, repeated up, inclusive down and uninstall", %{opts: opts} do
      assert version() == 0
      assert :ok = Ecto.Migrator.up(Repo, 1, Install, opts)
      assert version() == 5
      assert comment() == "cortex_ex:version=5"
      assert :ok = Ecto.Migrator.up(Repo, 4, V4, opts)
      assert :ok = Ecto.Migrator.down(Repo, 4, V4, opts)
      assert version() == 3
      assert comment() == "cortex_ex:version=3"
      assert :ok = Ecto.Migrator.down(Repo, 1, Install, opts)
      assert version() == 0
    end

    test "v5 upgrade and rollback leave permanent permissions, grants and audit history intact",
         %{opts: opts} do
      :ok = Ecto.Migrator.up(Repo, 4, V4, opts)
      Repo.query!("COMMENT ON TABLE cortex_ex_users IS NULL")
      assert version() == 4
      :ok = Ecto.Migrator.up(Repo, 5, V5, opts)
      assert version() == 5
      assert Repo.query!("SELECT count(*) FROM cortex_ex_incidents").rows == [[0]]
      :ok = Ecto.Migrator.down(Repo, 5, V5, opts)
      assert version() == 4
      assert Repo.query!("SELECT to_regclass('cortex_ex_incidents')").rows == [[nil]]
      assert Repo.query!("SELECT count(*) FROM cortex_ex_grants").rows == [[0]]
    end

    test "a legacy schema is read without writes and adopts the marker on change", %{opts: opts} do
      assert :ok = Ecto.Migrator.up(Repo, 2, Legacy, opts)
      Repo.query!("COMMENT ON TABLE cortex_ex_users IS 'owner''s note'")

      Repo.query!(
        "INSERT INTO cortex_ex_users (email,can_read_data,inserted_at,updated_at) VALUES ('a@example.org',true,now(),now())"
      )

      Repo.query!("INSERT INTO cortex_ex_audit_log (action,inserted_at) VALUES ('initial',now())")
      assert version() == 2
      assert comment() == "owner's note"
      assert :ok = Ecto.Migrator.up(Repo, 4, V4, opts)
      assert comment() == "cortex_ex:version=4\nowner's note"
      assert :ok = Ecto.Migrator.down(Repo, 4, V4, opts)
      assert comment() == "cortex_ex:version=3\nowner's note"

      assert Repo.query!("SELECT can_read_data,can_intrusive FROM cortex_ex_users").rows == [
               [true, false]
             ]

      assert Repo.query!("SELECT action FROM cortex_ex_audit_log").rows == [["initial"]]
    end

    test "a failed host migration rolls back DDL and the version", %{opts: opts} do
      :ok = Ecto.Migrator.up(Repo, 2, Legacy, opts)

      assert_raise RuntimeError, "failure after marker", fn ->
        Ecto.Migrator.up(Repo, 4, Fail, opts)
      end

      assert version() == 2
      assert is_nil(comment())
    end

    test "explicit prefixes isolate tenants and multiple changes use the flushed version", %{
      schema: schema
    } do
      other = schema <> "_other"
      Repo.query!("CREATE SCHEMA #{other}")
      opts = [prefix: other, log: false]

      try do
        assert :ok = Ecto.Migrator.up(Repo, 3, Partial, opts)
        assert version() == 0
        assert Migration.migrated_version(repo: Repo, prefix: other) == 3
        assert :ok = Ecto.Migrator.down(Repo, 3, Partial, opts)
        assert Migration.migrated_version(repo: Repo, prefix: other) == 1
        assert version() == 0
      after
        Repo.query!("DROP SCHEMA #{other} CASCADE")
      end
    end

    test "rejects missing schemas, broken installations and incompatible markers", %{opts: opts} do
      assert_raise ArgumentError, fn ->
        Migration.migrated_version(repo: Repo, prefix: "no such 'schema")
      end

      :ok = Ecto.Migrator.up(Repo, 1, Install, opts)
      Repo.query!("COMMENT ON TABLE cortex_ex_users IS 'cortex_ex:version=6'")
      assert_raise RuntimeError, ~r/newer/, fn -> Ecto.Migrator.down(Repo, 1, Install, opts) end
      Repo.query!("COMMENT ON TABLE cortex_ex_users IS 'cortex_ex:version=2'")
      assert_raise RuntimeError, ~r/does not match/, fn -> version() end
      Repo.query!("COMMENT ON TABLE cortex_ex_users IS NULL")
      Repo.query!("ALTER TABLE cortex_ex_users DROP COLUMN can_read_data")
      assert_raise RuntimeError, ~r/Inconsistent/, fn -> version() end
      Repo.query!("DROP TABLE cortex_ex_audit_log")
      assert_raise RuntimeError, ~r/Incomplete/, fn -> version() end
    end
  end
end
