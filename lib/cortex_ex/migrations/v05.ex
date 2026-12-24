if Code.ensure_loaded?(Ecto.Migration) do
  defmodule CortexEx.Migrations.V05 do
    @moduledoc false
    use Ecto.Migration

    def up(opts) do
      prefix = opts[:prefix]

      create_if_not_exists table(:cortex_ex_incidents, prefix: prefix, primary_key: false) do
        add(:id, :uuid, primary_key: true)
        add(:node, :string, null: false)
        add(:version, :string, null: false)
        add(:kind, :string, null: false)
        add(:captured_at, :utc_datetime_usec, null: false)
        add(:expires_at, :utc_datetime_usec, null: false)
        add(:summary, :map, null: false)
        add(:evidence, :map, null: false)
      end

      create_if_not_exists(
        index(:cortex_ex_incidents, [:node, :captured_at, :id], prefix: prefix)
      )

      create_if_not_exists(index(:cortex_ex_incidents, [:expires_at], prefix: prefix))
    end

    def down(opts), do: drop_if_exists(table(:cortex_ex_incidents, prefix: opts[:prefix]))
  end
end
