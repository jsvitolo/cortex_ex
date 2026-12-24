defmodule CortexEx.CowboyStream do
  @moduledoc """
  Optional first Cowboy 2 stream handler. Tracks live streams by connection
  without retaining requests. Cowboy owns the downstream handler state.
  """
  @compile {:no_warn_undefined, :cowboy_stream}

  def children do
    if Code.ensure_loaded?(:cowboy_stream),
      do: [{Registry, keys: :duplicate, name: __MODULE__}],
      else: []
  end

  def init(id, req, opts) do
    {commands, state} = :cowboy_stream.init(id, req, opts)
    ref = req.ref
    track(fn -> Registry.register(__MODULE__, ref, id) end)
    {commands, {ref, state}}
  end

  def data(id, fin, data, {ref, state}) do
    {commands, next} = :cowboy_stream.data(id, fin, data, state)
    {commands, {ref, next}}
  end

  def info(id, message, {ref, state}) do
    {commands, next} = :cowboy_stream.info(id, message, state)
    {commands, {ref, next}}
  end

  def terminate(id, reason, {ref, state}) do
    :cowboy_stream.terminate(id, reason, state)
  after
    track(fn -> Registry.unregister_match(__MODULE__, ref, id) end)
  end

  def early_error(id, reason, req, resp, opts),
    do: :cowboy_stream.early_error(id, reason, req, resp, opts)

  # A registry restart must never break a request. Registry also removes
  # entries when a connection exits without terminating its streams.
  defp track(fun) do
    fun.()
  catch
    _, _ -> :ok
  end

  @doc false
  def counts(ref) do
    if Registry.count(__MODULE__) <= 20_000 do
      entries = Registry.lookup(__MODULE__, ref)
      {length(entries), entries |> Enum.uniq_by(&elem(&1, 0)) |> length()}
    end
  catch
    _, _ -> nil
  end
end
