if Code.ensure_loaded?(Ecto.Migration) do
  defmodule CortexEx.Migrations.Postgres do
    @moduledoc false
    alias CortexEx.Migration

    @marker "cortex_ex:version="
    @users ~w(email role can_write inserted_by inserted_at updated_at)
    @audit ~w(actor_email action tool_name args result_status metadata inserted_at)
    @incidents ~w(id node version kind captured_at expires_at summary evidence)
    @grants ~w(email permission incident reason approved_by granted_at expires_at revoked_by)

    # Never resolve individual relations through search_path. A table in a
    # fallback schema must not affect detection or become a rollback target.
    @catalog """
    SELECT n.nspname::text, c.relname::text, pg_catalog.obj_description(c.oid, 'pg_class'),
           ARRAY(SELECT a.attname::text FROM pg_catalog.pg_attribute a
                 WHERE c.relkind IN ('r', 'p') AND a.attrelid = c.oid
                   AND a.attnum > 0 AND NOT a.attisdropped)
    FROM pg_catalog.pg_namespace n
    LEFT JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid
      AND c.relname IN ('cortex_ex_users','cortex_ex_audit_log','cortex_ex_grants','cortex_ex_incidents')
    WHERE n.nspname::text = COALESCE($1::text, current_schema()::text)
    """

    def read(repo, prefix) do
      case repo.query!(@catalog, [prefix], log: false).rows do
        [] ->
          raise ArgumentError, "CortexEx migration schema does not exist"

        [[schema, nil, _, _]] ->
          %{prefix: schema, version: 0, comment: nil}

        [[schema, _, _, _] | _] = rows ->
          columns = Map.new(rows, fn [_, table, _, cols] -> {table, cols} end)
          version = infer(columns)

          comment =
            Enum.find_value(rows, fn [_, table, text, _] ->
              if table == "cortex_ex_users", do: text
            end)

          %{prefix: schema, version: version, comment: original_comment(comment, version)}
      end
    end

    defp infer(tables) do
      users = tables["cortex_ex_users"] || []
      audit = tables["cortex_ex_audit_log"] || []
      grants = tables["cortex_ex_grants"]
      incidents = tables["cortex_ex_incidents"]

      unless @users -- users == [] and @audit -- audit == [] and
               (is_nil(grants) or @grants -- grants == []) and
               (is_nil(incidents) or @incidents -- incidents == []) do
        raise "Incomplete CortexEx tables. Check the schema before migrating."
      end

      case {"can_read_data" in users, "can_intrusive" in users, grants != nil, incidents != nil} do
        {false, false, false, false} -> 1
        {true, false, false, false} -> 2
        {true, true, false, false} -> 3
        {true, true, true, false} -> 4
        {true, true, true, true} -> 5
        _ -> raise "Inconsistent CortexEx migration sequence"
      end
    end

    defp original_comment(@marker <> rest, version) do
      [number | tail] = String.split(rest, "\n", parts: 2)
      current = Migration.current_version()

      case Integer.parse(number) do
        {^version, ""} -> List.first(tail)
        {newer, ""} when newer > current -> raise "CortexEx database is newer than this release"
        _ -> raise "CortexEx version marker does not match the installed schema"
      end
    end

    defp original_comment(comment, _), do: comment

    def record(_repo, _state, 0), do: :ok

    def record(repo, state, version) do
      marker = @marker <> Integer.to_string(version)
      comment = if state.comment, do: marker <> "\n" <> state.comment, else: marker
      # COMMENT is a utility statement. PostgreSQL quotes the identifier and
      # original comment as a literal, including embedded quotes and newlines.
      [[sql]] =
        repo.query!(
          "SELECT pg_catalog.format('COMMENT ON TABLE %I.cortex_ex_users IS %L', $1::text, $2::text)",
          [state.prefix, comment],
          log: false
        ).rows

      repo.query!(sql, [], log: false)
    end
  end
end
