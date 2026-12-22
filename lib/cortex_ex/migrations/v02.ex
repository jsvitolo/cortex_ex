if Code.ensure_loaded?(Ecto.Migration) do
  defmodule CortexEx.Migrations.V02 do
    @moduledoc false
    # Adds the per-member flag for tools that return application data.

    use Ecto.Migration

    def up(opts) do
      alter table(:cortex_ex_users, prefix: opts[:prefix]) do
        add_if_not_exists(:can_read_data, :boolean, null: false, default: false)
      end
    end

    def down(opts) do
      alter table(:cortex_ex_users, prefix: opts[:prefix]) do
        remove_if_exists(:can_read_data, :boolean)
      end
    end
  end
end
