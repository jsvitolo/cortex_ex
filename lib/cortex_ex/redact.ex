defmodule CortexEx.Redact do
  @moduledoc """
  Replaces values stored under sensitive-looking keys before a term is
  returned to a caller. Applies to map keys, keyword lists and `{key, value}`
  tuples (such as ETS rows), down to 20 levels of nesting.

  A key is sensitive when its name, lowercased, contains one of the default
  patterns or one of `config :cortex_ex, redact_keys: [...]`. This catches
  credentials kept under obvious names; it does not find personal data in
  free text or under neutral names, which is what the `:read_data`
  permission is for.
  """

  @default_patterns ~w(password passwd secret token api_key apikey private_key access_key credential authorization cookie)
  @max_depth 20
  @filtered "[FILTERED]"

  @spec term(term()) :: term()
  def term(term), do: redact(term, patterns(), 0)

  @doc false
  def patterns do
    extra =
      :cortex_ex
      |> Application.get_env(:redact_keys, [])
      |> Enum.map(&String.downcase(to_string(&1)))

    @default_patterns ++ extra
  end

  defp redact(term, _patterns, depth) when depth > @max_depth, do: term

  defp redact(%{__struct__: _} = struct, patterns, depth) do
    struct
    |> Map.from_struct()
    |> redact(patterns, depth)
    |> Map.put(:__struct__, struct.__struct__)
  end

  defp redact(map, patterns, depth) when is_map(map) do
    Map.new(map, fn {k, v} -> {k, value(k, v, patterns, depth)} end)
  end

  defp redact(list, patterns, depth) when is_list(list) do
    Enum.map(list, &redact(&1, patterns, depth + 1))
  end

  defp redact({k, v}, patterns, depth) when is_atom(k) or is_binary(k) do
    {k, value(k, v, patterns, depth)}
  end

  defp redact(tuple, patterns, depth) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(&redact(&1, patterns, depth + 1)) |> List.to_tuple()
  end

  defp redact(other, _patterns, _depth), do: other

  defp value(key, value, patterns, depth) do
    if sensitive?(key, patterns), do: @filtered, else: redact(value, patterns, depth + 1)
  end

  defp sensitive?(key, patterns) when is_atom(key) or is_binary(key) do
    name = key |> to_string() |> String.downcase()
    Enum.any?(patterns, &String.contains?(name, &1))
  end

  defp sensitive?(_key, _patterns), do: false
end
