if Code.ensure_loaded?(Ecto.Query) do
  defmodule CortexEx.Recorder.IncidentStore do
    @moduledoc false
    use Ecto.Schema
    import Ecto.Query

    @primary_key {:id, :binary_id, autogenerate: false}
    schema "cortex_ex_incidents" do
      field(:node, :string)
      field(:version, :string)
      field(:kind, :string)
      field(:captured_at, :utc_datetime_usec)
      field(:expires_at, :utc_datetime_usec)
      field(:summary, :map)
      field(:evidence, :map)
    end

    def id, do: Ecto.UUID.generate()

    defp options(config),
      do: [prefix: config.prefix, timeout: 1_000, log: false, telemetry_event: nil]

    def write(config, rows) do
      opts = options(config) ++ [on_conflict: :nothing, conflict_target: :id]
      config.repo.insert_all(__MODULE__, rows, opts)
    end

    def prune(config) do
      expired =
        from(r in __MODULE__,
          where: r.expires_at <= fragment("timezone('UTC', CURRENT_TIMESTAMP)"),
          order_by: r.expires_at,
          limit: 500,
          select: r.id
        )

      query = from(r in __MODULE__, where: r.id in subquery(expired))
      config.repo.delete_all(query, options(config))
    end

    def read(config, args) do
      node = Map.get(args, "node", config.node)

      query =
        from(r in __MODULE__,
          where:
            r.node == ^node and r.expires_at > fragment("timezone('UTC', CURRENT_TIMESTAMP)"),
          select: map(r, [:id, :node, :version, :kind, :captured_at, :expires_at, :summary])
        )

      if id = args["id"] do
        query = from(r in query, where: r.id == ^id, select_merge: %{evidence: r.evidence})
        config.repo.one(query, options(config)) || {:error, "Archived sample not found"}
      else
        kind = Map.get(args, "kind", "incident")
        query = if kind == "all", do: query, else: where(query, [r], r.kind == ^kind)
        query = if v = args["version"], do: where(query, [r], r.version == ^v), else: query
        query = if t = args["since"], do: where(query, [r], r.captured_at >= ^t), else: query
        query = if t = args["before"], do: where(query, [r], r.captured_at < ^t), else: query
        limit = Map.get(args, "limit", 10)
        query = from(r in query, order_by: [desc: r.captured_at, desc: r.id], limit: ^limit)
        %{node: node, samples: config.repo.all(query, options(config))}
      end
    end
  end
end
