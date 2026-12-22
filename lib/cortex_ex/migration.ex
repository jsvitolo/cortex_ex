if Code.ensure_loaded?(Ecto.Migration) do
  defmodule CortexEx.Migration do
    @moduledoc """
    Migrations for the tables cortex_ex needs in the host app's database.

    Create a migration in the host app:

        defmodule MyApp.Repo.Migrations.AddCortexEx do
          use Ecto.Migration

          def up, do: CortexEx.Migration.up()
          def down, do: CortexEx.Migration.down()
        end

    Accepts `prefix: "schema_name"` on both `up/1` and `down/1`.

    ## Upgrading

    Each release that changes the tables adds a version. `up/1` runs every
    version up to `:version` (default: the latest) and is safe to run again.
    To upgrade an app that already ran an earlier version, add a migration:

        defmodule MyApp.Repo.Migrations.UpgradeCortexExV4 do
          use Ecto.Migration

          def up, do: CortexEx.Migration.up(version: 4)
          def down, do: CortexEx.Migration.down(version: 4)
        end

    `down/1` undoes versions from the latest down to `:version` (default: 1,
    which removes the tables).

    Versions:

      * 1 — `cortex_ex_users` and `cortex_ex_audit_log`
      * 2 — `cortex_ex_users.can_read_data`
      * 3 — `cortex_ex_users.can_intrusive`
      * 4 — `cortex_ex_grants`
    """

    @current_version 4

    def up(opts \\ []) do
      for v <- 1..Keyword.get(opts, :version, @current_version), do: migration(v).up(opts)
      :ok
    end

    def down(opts \\ []) do
      for v <- @current_version..Keyword.get(opts, :version, 1)//-1, do: migration(v).down(opts)
      :ok
    end

    def migrated_version, do: @current_version

    defp migration(1), do: CortexEx.Migrations.V01
    defp migration(2), do: CortexEx.Migrations.V02
    defp migration(3), do: CortexEx.Migrations.V03
    defp migration(4), do: CortexEx.Migrations.V04
  end
end
