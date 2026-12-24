if Code.ensure_loaded?(Ecto.Migration) do
  defmodule CortexEx.Migration do
    @moduledoc """
    Versioned migrations for the host application's Ecto repository.

        defmodule MyApp.Repo.Migrations.AddCortexEx do
          use Ecto.Migration

          def up, do: CortexEx.Migration.up()
          def down, do: CortexEx.Migration.down()
        end

    For an upgrade from v3 to v4, add a new host migration with these callbacks:

        def up, do: CortexEx.Migration.up(version: 4)
        def down, do: CortexEx.Migration.down(version: 4)

    Both bounds are inclusive. Rolling back v4 removes grants, leaving v3.
    An unqualified down removes all CortexEx tables, including audit history.
    Use explicit up/down callbacks in a transactional migration.

    PostgreSQL tracks the installed version per schema. Unmarked installations
    are recognized by their existing tables and columns. Other adapters retain
    the previous replay behavior and do not support installed-version reads.

      * 1 — users and audit log
      * 2 — can_read_data
      * 3 — can_intrusive
      * 4 — temporary grants
      * 5 — incident and snapshot archive
    """

    import Ecto.Migration, only: [direction: 0, flush: 0]
    alias CortexEx.Migrations.Postgres

    @versions %{
      1 => CortexEx.Migrations.V01,
      2 => CortexEx.Migrations.V02,
      3 => CortexEx.Migrations.V03,
      4 => CortexEx.Migrations.V04,
      5 => CortexEx.Migrations.V05
    }
    @current_version map_size(@versions)

    @doc "Latest schema version shipped with this release."
    def current_version, do: @current_version

    @doc """
    Read the installed PostgreSQL version, or zero for an empty schema.
    Accepts `:repo` and `:prefix`. Defaults to the active migrator or the
    configured CortexEx repo. Database and inconsistent schema errors propagate.
    """
    def migrated_version(opts \\ []) do
      opts = Keyword.validate!(opts, [:repo, :prefix])
      {repo, prefix} = context(opts)

      unless repo.__adapter__() == Ecto.Adapters.Postgres do
        raise ArgumentError, "installed version detection requires PostgreSQL"
      end

      Postgres.read(repo, prefix).version
    end

    @doc "Apply pending versions through :version (default: current_version/0)."
    def up(opts \\ []), do: change(:up, opts)

    @doc "Undo installed versions through :version (default: 1, a full uninstall)."
    def down(opts \\ []), do: change(:down, opts)

    defp change(direction, opts) do
      opts = Keyword.validate!(opts, [:version, :prefix])
      target = Keyword.get(opts, :version, if(direction == :up, do: @current_version, else: 1))

      unless target in 1..@current_version do
        raise ArgumentError, "expected :version in 1..#{@current_version}"
      end

      repo = Ecto.Migration.repo()
      prefix = effective_prefix(repo, Ecto.Migration.prefix(), opts)

      if repo.__adapter__() == Ecto.Adapters.Postgres do
        # Resolve previously queued DDL before reading the catalog. This also
        # supports multiple CortexEx calls in one host migration.
        flush()
        state = Postgres.read(repo, prefix)
        range = versions(direction, state.version, target)

        unless Enum.empty?(range) do
          run(range, direction, Keyword.put(opts, :prefix, state.prefix))
          flush()
          Postgres.record(repo, state, if(direction == :up, do: target, else: target - 1))
        end
      else
        initial = if direction == :up, do: 0, else: @current_version
        run(versions(direction, initial, target), direction, opts)
      end

      :ok
    end

    defp versions(:up, installed, target), do: (installed + 1)..target//1
    defp versions(:down, installed, target), do: installed..target//-1

    defp run(range, direction, opts) do
      for version <- range, do: apply(Map.fetch!(@versions, version), direction, [opts])
    end

    defp context(opts) do
      {default, prefix} = migration_context()

      repo =
        opts[:repo] || default || raise ArgumentError, "pass :repo or configure :cortex_ex, :repo"

      {repo, effective_prefix(repo, prefix, opts)}
    end

    defp migration_context do
      {Ecto.Migration.repo(), Ecto.Migration.prefix()}
    rescue
      # Ecto raises when these helpers are called outside a migration runner.
      RuntimeError -> {Application.get_env(:cortex_ex, :repo), nil}
    end

    defp effective_prefix(repo, runner, opts) do
      prefix =
        case opts[:prefix] do
          nil -> runner || repo.config()[:migration_default_prefix]
          value when is_binary(value) and value != "" -> value
          value when is_atom(value) and not is_boolean(value) -> Atom.to_string(value)
          _ -> raise ArgumentError, "expected a non-empty schema prefix"
        end

      prefix = if prefix, do: to_string(prefix)

      if runner && runner != prefix,
        do: raise(ArgumentError, "prefix differs from the Ecto migrator")

      prefix
    end
  end
end
