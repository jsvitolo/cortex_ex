if Code.ensure_loaded?(Ecto.Query) and Code.ensure_loaded?(Oban.Job) do
  defmodule CortexEx.Diagnostics.ObanBacklog do
    @moduledoc false
    import Ecto.Query

    # Use Oban's repo dispatch so prefixes and dynamic repos stay isolated.
    def read(conf, queue) do
      opts = [queue: false, timeout: 500, log: false, telemetry_event: nil]

      available =
        from(j in Oban.Job,
          where: j.queue == ^queue and j.state == "available",
          order_by: [asc: j.scheduled_at],
          select: j.scheduled_at,
          limit: 101
        )

      retryable =
        from(j in Oban.Job,
          where: j.queue == ^queue and j.state == "retryable",
          select: 1,
          limit: 101
        )

      times = Oban.Repo.all(conf, available, opts)
      retries = Oban.Repo.all(conf, retryable, opts)

      oldest =
        if times != [], do: max(0, DateTime.diff(DateTime.utc_now(), hd(times), :millisecond))

      %{
        status: :ok,
        scope: :repo_prefix_queue,
        oldest_available_ms: oldest,
        available: min(length(times), 100),
        available_truncated: length(times) > 100,
        retryable: min(length(retries), 100),
        retryable_truncated: length(retries) > 100
      }
    end
  end
end
