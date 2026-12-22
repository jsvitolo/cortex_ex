defmodule CortexEx.RuntimeInspection.PortTrace do
  @moduledoc false
  alias CortexEx.Diagnostics.Sockets
  @compile {:no_warn_undefined, :trace}
  @max_ports 256
  @max_events 200

  def run(id, duration) do
    ports = Port.list()
    target = if id, do: Enum.find(ports, &(inspect(&1) == id)), else: :all

    cond do
      not Code.ensure_loaded?(:trace) or not function_exported?(:trace, :port, 4) ->
        {:error, "Port tracing requires OTP 27+"}

      is_nil(target) ->
        {:error, "Local BEAM port unavailable"}

      target == :all and length(ports) > @max_ports ->
        {:error, "More than 256 ports. Select one port."}

      true ->
        trace(target, if(id, do: [target], else: ports), duration)
    end
  end

  defp trace(target, ports, duration) do
    Process.flag(:sensitive, true)
    session = :trace.session_create(:cortex_ex_ports, self(), [])

    try do
      # Never enable send/receive. Only lifecycle notifications enter this
      # process. Derive traffic from periodic port counters instead.
      :trace.port(session, target, true, [:ports])
      start = now()

      state = %{
        events: 0,
        opened: 0,
        closed: 0,
        input_bytes: 0,
        output_bytes: 0,
        lost_counters: 0,
        previous: Map.new(ports, &{&1, Sockets.volume(&1)})
      }

      {state, stop} = collect(state, start + duration, start + 25)

      result =
        state
        |> Map.delete(:previous)
        |> Map.merge(%{
          stop: stop,
          elapsed_ms: now() - start,
          scope: if(target == :all, do: :all, else: inspect(target)),
          interpretation:
            "Sampled byte deltas are lower bounds. Short-lived ports and final writes before close may be missed."
        })

      {:ok, result}
    after
      :trace.session_destroy(session)
    end
  rescue
    _ -> {:error, "Port tracing unavailable"}
  end

  defp collect(state, deadline, tick) do
    now = now()

    cond do
      state.events >= @max_events ->
        {sample(state), :event_limit}

      now >= deadline ->
        {sample(state), :duration}

      now >= tick ->
        collect(sample(state), deadline, now + 25)

      true ->
        receive do
          {:trace, port, :open, _, _} ->
            state = %{
              state
              | opened: state.opened + 1,
                previous: Map.put_new(state.previous, port, {0, 0})
            }

            next(state, deadline, tick)

          {:trace, port, :closed, _} ->
            state = %{
              state
              | closed: state.closed + 1,
                previous: Map.delete(state.previous, port),
                lost_counters: state.lost_counters + 1
            }

            next(state, deadline, tick)

          {:trace, _, _, _} ->
            next(state, deadline, tick)
        after
          min(deadline, tick) - now -> collect(state, deadline, tick)
        end
    end
  end

  defp next(state, deadline, tick),
    do: collect(%{state | events: state.events + 1}, deadline, tick)

  defp sample(state) do
    Enum.reduce(state.previous, state, fn {port, before}, acc ->
      case {before, Sockets.volume(port)} do
        {{i, o}, {input, output} = current} ->
          %{
            acc
            | input_bytes: acc.input_bytes + max(0, input - i),
              output_bytes: acc.output_bytes + max(0, output - o),
              previous: Map.put(acc.previous, port, current)
          }

        _ ->
          %{acc | previous: Map.delete(acc.previous, port)}
      end
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
