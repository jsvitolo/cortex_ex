if Code.ensure_loaded?(Ecto.Schema) do
  defmodule CortexEx.Users.Grant do
    @moduledoc false
    use Ecto.Schema

    schema "cortex_ex_grants" do
      field(:email, :string)
      field(:permission, :string)
      field(:incident, :string)
      field(:reason, :string)
      field(:approved_by, :string)
      field(:granted_at, :utc_datetime_usec)
      field(:expires_at, :utc_datetime_usec)
      field(:revoked_at, :utc_datetime_usec)
      field(:revoked_by, :string)
    end

    def public(grant), do: Map.take(grant, __schema__(:fields))
  end
end
