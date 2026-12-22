if System.get_env("CORTEX_TEST_POSTGRES_URL") do
  defmodule CortexEx.RuntimeInspectionMigrationTest do
    use ExUnit.Case

    defmodule Repo do
      use Ecto.Repo, otp_app: :cortex_ex, adapter: Ecto.Adapters.Postgres
    end

    defmodule Previous do
      use Ecto.Migration
      def up, do: CortexEx.Migration.up(version: 2, prefix: prefix())
    end

    defmodule Upgrade do
      use Ecto.Migration
      def up, do: CortexEx.Migration.up(version: 3, prefix: prefix())
      def down, do: CortexEx.Migration.down(version: 3, prefix: prefix())
    end

    test "upgrade leaves existing members opted out and rollback preserves data access" do
      start_supervised!({Repo, url: System.fetch_env!("CORTEX_TEST_POSTGRES_URL"), log: false})
      prefix = "cx_inspection_#{System.unique_integer([:positive])}"
      opts = [prefix: prefix, log: false]
      table = "#{prefix}.cortex_ex_users"
      Repo.query!("CREATE SCHEMA #{prefix}")

      try do
        :ok = Ecto.Migrator.up(Repo, 2, Previous, opts)

        Repo.query!(
          "INSERT INTO #{table} (email, can_read_data, inserted_at, updated_at) VALUES ('member@example.org', true, now(), now())"
        )

        :ok = Ecto.Migrator.up(Repo, 3, Upgrade, opts)
        user = Repo.one!(CortexEx.Users.User, prefix: prefix)
        assert user.can_intrusive == false
        assert Repo.update!(Ecto.Changeset.change(user, can_intrusive: true)).can_intrusive
        :ok = Ecto.Migrator.down(Repo, 3, Upgrade, opts)
        result = Repo.query!("SELECT * FROM #{table}")
        refute "can_intrusive" in result.columns
        assert Repo.query!("SELECT can_read_data FROM #{table}").rows == [[true]]
      after
        Repo.query!("DROP SCHEMA #{prefix} CASCADE")
      end
    end
  end
end
