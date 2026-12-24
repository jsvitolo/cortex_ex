defmodule CortexEx.RequestTracker.Plug do
  @moduledoc false
  @behaviour Plug
  @key {__MODULE__, :request_id}

  @doc false
  def current_id, do: Process.get(@key)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    start_time = System.monotonic_time(:millisecond)

    # Headers can be reused by clients. Generate a fresh ID for each request.
    id = CortexEx.RequestTracker.generate_id()
    Process.put(@key, id)

    Plug.Conn.register_before_send(conn, fn conn ->
      duration = System.monotonic_time(:millisecond) - start_time
      if current_id() == id, do: Process.delete(@key)
      CortexEx.RequestTracker.track_request(conn, duration, id)
      conn
    end)
  end
end
