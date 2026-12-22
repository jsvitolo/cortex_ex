defmodule CortexEx.Diagnostics.TelemetryHandlers do
  @moduledoc false
  alias CortexEx.Diagnostics

  @compile {:no_warn_undefined, :telemetry}
  @max 2000

  # list_handlers returns configs, IDs and potentially large closures. Keep
  # them out of the caller, the recorder and all diagnostic responses.
  def inventory do
    if Code.ensure_loaded?(:telemetry) and Process.whereis(:telemetry_handler_table) != nil do
      parent = self()
      token = make_ref()

      {worker, monitor} =
        :erlang.spawn_opt(
          fn ->
            result =
              try do
                entries = :telemetry.list_handlers([])

                if length(entries) > @max do
                  {:error, :too_many_registrations}
                else
                  {:ok, group(entries)}
                end
              rescue
                _ -> {:error, :unavailable}
              end

            send(parent, {token, result})
          end,
          [:monitor, {:max_heap_size, %{size: 500_000, kill: true, error_logger: false}}]
        )

      receive do
        {^token, result} ->
          Process.demonitor(monitor, [:flush])
          result

        {:DOWN, ^monitor, :process, ^worker, _} ->
          {:error, :interrupted}
      after
        150 ->
          Process.exit(worker, :kill)
          Process.demonitor(monitor, [:flush])
          {:error, :timeout}
      end
    else
      {:error, :unavailable}
    end
  end

  defp group(entries) do
    entries
    |> Enum.reject(fn item ->
      item.function == (&CortexEx.RuntimeInspection.HandlerWatch.failure/4) or
        item.function == (&CortexEx.RuntimeInspection.BanditWatch.event/4)
    end)
    |> Enum.frequencies_by(fn item ->
      fun = item.function
      {:module, m} = Function.info(fun, :module)
      {:name, f} = Function.info(fun, :name)
      {:arity, a} = Function.info(fun, :arity)
      {:type, type} = Function.info(fun, :type)
      {item.event_name, {m, f, a}, type}
    end)
    |> Enum.map(fn {{event, {m, f, a} = mfa, type}, n} ->
      status =
        cond do
          type == :local -> :local
          not :erlang.module_loaded(m) -> :unloaded
          function_exported?(m, f, a) -> :exported
          true -> :missing
        end

      %{event: event, mfa: mfa, registrations: n, status: status}
    end)
    |> Enum.sort_by(fn row ->
      {row.status != :missing, -row.registrations, row.event, row.mfa}
    end)
  end

  def select(rows, nil), do: rows
  def select(rows, event), do: Enum.filter(rows, &(&1.event == event))

  def describe(row) do
    {m, f, a} = row.mfa

    row
    |> Map.update!(:event, fn parts -> Enum.map(parts, &Atom.to_string/1) end)
    |> Map.delete(:mfa)
    |> Map.put(:function, Exception.format_mfa(m, f, a))
    |> Map.put(:possible_duplicate, row.registrations > 1)
  end

  def summary(rows) do
    %{
      status: :ok,
      registrations: Enum.sum(Enum.map(rows, & &1.registrations)),
      events: length(Enum.uniq_by(rows, & &1.event)),
      duplicate_groups: Enum.count(rows, &(&1.registrations > 1)),
      missing_functions: Enum.count(rows, &(&1.status == :missing))
    }
  end

  def diagnostics do
    case inventory() do
      {:error, reason} ->
        {%{status: reason}, []}

      {:ok, rows} ->
        stats = summary(rows)

        findings =
          for {type, n, examples, step} <- [
                {:telemetry_missing_function, stats.missing_functions,
                 Enum.filter(rows, &(&1.status == :missing)),
                 "Verify the exported callback before the next event. A failing handler may detach from all its events."},
                {:telemetry_duplicate_handler, stats.duplicate_groups,
                 Enum.filter(rows, &(&1.registrations > 1)),
                 "Check telemetry_handlers for repeated registration on the same event. Different configurations can be intentional."}
              ],
              n > 0 do
            Diagnostics.finding(
              type,
              false,
              %{groups: n, examples: Enum.map(Enum.take(examples, 3), &describe/1)},
              step,
              n
            )
          end

        {stats, findings}
    end
  end
end
