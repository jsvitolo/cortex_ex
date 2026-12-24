defmodule CortexEx.Diagnostics.RuntimeCode do
  @moduledoc false

  def native(modules, limit) do
    rows = for {mod, _} <- modules, do: native_row(mod)

    visible = Enum.filter(rows, &(&1 && &1.count > 0))

    %{
      scanned: length(rows),
      unavailable: Enum.count(rows, &is_nil/1),
      total: length(visible),
      modules: Enum.take(visible, limit)
    }
  end

  defp native_row(mod) do
    nifs = :erlang.get_module_info(mod, :nifs)

    %{
      module: inspect(mod),
      count: length(nifs),
      functions:
        nifs
        |> Enum.sort()
        |> Enum.take(20)
        |> Enum.map(fn {name, arity} -> "#{name}/#{arity}" end)
    }
  rescue
    ArgumentError -> nil
  end

  def stale(modules, pid, limit, targeted?) do
    {old, current} = Enum.split_with(modules, fn {mod, _} -> :erlang.check_old_code(mod) end)
    statuses = disk_status(old ++ current)

    rows =
      for {entries, old?} <- [{old, true}, {current, false}], {mod, _} <- entries do
        %{module: inspect(mod), old_code: old?, beam: Map.get(statuses, mod, :unavailable)}
      end

    findings =
      rows
      |> Enum.filter(&(targeted? or &1.old_code or &1.beam in [:modified, :missing]))
      |> Enum.sort_by(fn row ->
        cond do
          row.old_code -> 0
          row.beam == :modified -> 1
          true -> 2
        end
      end)

    checks = references(old, pid, limit)

    %{
      scanned: length(rows),
      beam_counts: Enum.frequencies_by(rows, & &1.beam),
      old_code_modules: length(old),
      total: length(findings),
      modules:
        findings
        |> Enum.take(limit)
        |> Enum.map(fn
          %{old_code: true} = row ->
            Map.put(row, :references, Map.get(checks, row.module, :not_checked))

          row ->
            row
        end)
    }
  end

  defp disk_status(entries) do
    {files, others} =
      Enum.split_with(entries, fn {mod, path} ->
        match?([_ | _], path) and not String.contains?(Atom.to_string(mod), ["/", "\\", <<0>>])
      end)

    skipped =
      Map.new(others, fn {mod, path} ->
        status =
          case path do
            :preloaded -> :preloaded
            :cover_compiled -> :cover_compiled
            [] -> :generated
            _ -> :unavailable
          end

        {mod, status}
      end)

    statuses =
      bounded(
        fn ->
          files
          |> Enum.map(&elem(&1, 0))
          |> :code.module_status()
          |> Map.new(fn {mod, status} -> {mod, beam_status(mod, status)} end)
        end,
        1500,
        %{}
      )

    Map.merge(skipped, statuses)
  end

  defp beam_status(_, :loaded), do: :matching
  defp beam_status(_, :removed), do: :missing
  # OTP also reports unreadable or malformed BEAM files as modified.
  defp beam_status(mod, :modified) do
    with {^mod, binary, _} <- :code.get_object_code(mod),
         {:ok, {^mod, digest}} <- :beam_lib.md5(binary),
         true <- digest != :erlang.get_module_info(mod, :md5) do
      :modified
    else
      _ -> :unavailable
    end
  end

  defp beam_status(_, _), do: :unavailable

  defp references([], _, _), do: %{}

  defp references(old, pid, limit) do
    processes = if pid, do: [pid], else: Process.list()
    sample = Enum.take(processes, 1000)

    old
    |> Enum.take(min(limit, 8))
    |> Map.new(fn {mod, _} ->
      result =
        bounded(
          fn ->
            results =
              Enum.map(sample, fn p ->
                {p, :erlang.check_process_code(p, mod, allow_gc: false)}
              end)

            holders = for {p, true} <- results, do: inspect(p)
            aborted = Enum.count(results, fn {_, value} -> value == :aborted end)

            %{
              eligible: length(processes),
              checked: length(results) - aborted,
              aborted: aborted,
              count: length(holders),
              pids: Enum.take(holders, limit)
            }
          end,
          150,
          :unavailable
        )

      {inspect(mod), result}
    end)
  end

  defp bounded(fun, timeout, fallback) do
    task =
      Task.async(fn ->
        try do
          fun.()
        rescue
          _ -> fallback
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> fallback
    end
  end
end
