defmodule CortexEx.Diagnostics.ModuleCode do
  @moduledoc false

  @max_bytes 8 * 1024 * 1024

  def run(mod, function, arity, limit) do
    {status, rows} =
      case definitions(mod) do
        {:ok, rows} ->
          {:available, rows}

        {:partial, rows} ->
          {:docs_only, rows}

        reason ->
          exports =
            for {name, n} <- :erlang.get_module_info(mod, :exports) do
              %{function: Atom.to_string(name), arity: n, kind: :export}
            end

          {reason, exports}
      end

    matches =
      Enum.filter(rows, fn row ->
        (is_nil(function) or row.function == function) and (is_nil(arity) or row.arity == arity)
      end)

    definitions = matches |> Enum.sort_by(&{&1.function, &1.arity}) |> Enum.take(limit)

    Jason.encode(%{
      module: inspect(mod),
      debug_info: status,
      total: length(matches),
      definitions: definitions
    })
  rescue
    ArgumentError -> {:error, "Module no longer available"}
  end

  # Read only the code path entry for a loaded module. Never follow a caller's
  # path or invoke a debug backend supplied by a BEAM.
  defp definitions(mod) do
    name = Atom.to_string(mod)

    with false <- String.contains?(name, ["/", "\\", <<0>>]),
         {^mod, binary, _} <- :code.get_object_code(mod),
         :ok <- size_check(binary),
         {:ok, {^mod, digest}} <- :beam_lib.md5(binary),
         ^digest <- :erlang.get_module_info(mod, :md5),
         {:ok, {^mod, [{~c"Dbgi", chunk}]}} <-
           :beam_lib.chunks(binary, [~c"Dbgi"], [:allow_missing_chunks]) do
      case decode(mod, chunk) do
        :unavailable -> documented(mod, binary)
        result -> result
      end
    else
      :too_large -> :too_large
      other when is_binary(other) -> :code_mismatch
      _ -> :beam_unavailable
    end
  rescue
    _ -> :unavailable
  end

  defp size_check(binary) when byte_size(binary) > @max_bytes, do: :too_large
  defp size_check(<<"FOR1", _::binary>>), do: :ok
  defp size_check(_), do: :unsupported

  # Debug terms can include variable names that were never interned in this VM.
  # Keep safe decoding and try public source annotations independently.
  defp documented(mod, binary) do
    with {:ok, {^mod, [{~c"Docs", chunk}]}} <- :beam_lib.chunks(binary, [~c"Docs"]),
         {:docs_v1, _, _, _, _, _, entries} <- safe_term(chunk) do
      source = :erlang.get_module_info(mod, :compile)[:source]
      file = if source, do: filename(to_string(source))

      rows =
        for {{kind, name, n}, _, _, _, %{source_annos: [anno | _]}} <- entries,
            kind in [:function, :macro] do
          %{
            function: Atom.to_string(name),
            arity: n,
            kind: kind,
            file: file,
            line: line(:erl_anno.line(anno))
          }
        end

      if rows == [], do: :unavailable, else: {:partial, rows}
    else
      _ -> :unavailable
    end
  end

  defp safe_term(<<131, 80, size::32, _::binary>>) when size > @max_bytes, do: :too_large

  defp safe_term(chunk) do
    :erlang.binary_to_term(chunk, [:safe])
  rescue
    ArgumentError -> :unavailable
  end

  defp decode(_, :missing_chunk), do: :missing
  defp decode(_, <<>>), do: :missing

  defp decode(mod, chunk) do
    case safe_term(chunk) do
      status when status in [:unavailable, :too_large] ->
        status

      {:debug_info_v1, :elixir_erl,
       {:elixir_v1, %{module: ^mod, file: file, definitions: defs}, _}} ->
        rows =
          for {{name, n}, kind, meta, clauses} <- defs,
              kind in [:def, :defp, :defmacro, :defmacrop] do
            %{
              function: Atom.to_string(name),
              arity: n,
              kind: kind,
              clauses: length(clauses),
              file: filename(file),
              line: line(meta[:line]),
              generated: meta[:generated] == true,
              context: context(meta[:context]),
              location: location(meta[:file])
            }
          end

        {:ok, rows}

      {:debug_info_v1, _, :none} ->
        :missing

      {:debug_info_v1, :erl_abstract_code, {:none, _}} ->
        :missing

      _ ->
        :unsupported
    end
  end

  defp filename(file) when is_binary(file) and byte_size(file) <= 4096 do
    basename = file |> String.replace("\\", "/") |> Path.basename()
    if byte_size(basename) <= 255 and String.valid?(basename), do: basename
  end

  defp filename(_), do: nil

  defp context(value) when is_atom(value) and not is_nil(value), do: inspect(value)
  defp context(_), do: nil
  defp line(value) when is_integer(value) and value > 0, do: value
  defp line(_), do: nil
  defp location({file, n}) when is_binary(file), do: %{file: filename(file), line: line(n)}
  defp location(_), do: nil
end
