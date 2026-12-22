if Code.ensure_loaded?(Ecto.Migration) do
  defmodule CortexEx.Migrations.V04 do
    @moduledoc false
    use Ecto.Migration

    def up(opts) do
      prefix = opts[:prefix]

      create_if_not_exists table(:cortex_ex_grants, prefix: prefix) do
        add(
          :email,
          references(:cortex_ex_users,
            column: :email,
            type: :string,
            on_delete: :delete_all,
            prefix: prefix
          ),
          null: false
        )

        add(:permission, :string, null: false)
        add(:incident, :string, null: false)
        add(:reason, :text, null: false)
        add(:approved_by, :string, null: false)
        add(:granted_at, :utc_datetime_usec, null: false)
        add(:expires_at, :utc_datetime_usec, null: false)
        add(:revoked_by, :string)
        add(:revoked_at, :utc_datetime_usec)
      end

      create_if_not_exists(
        index(:cortex_ex_grants, [:email, :permission, :expires_at], prefix: prefix)
      )
    end

    def down(opts), do: drop_if_exists(table(:cortex_ex_grants, prefix: opts[:prefix]))
  end
end
