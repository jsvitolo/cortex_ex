defmodule CortexEx.MCP.Tools.CrashDump do
  @moduledoc false
  alias CortexEx.Diagnostics.CrashDump

  def tools do
    [
      %{
        name: "crash_dump",
        access: :read_data,
        description: """
        Analyze an authorized offline erl_crash.dump by configured ID. Returns
        classified causes, stack categories, memory and bounded process, mailbox,
        ETS and port rankings. Check coverage before interpreting partial results.
        Never accepts a path or returns raw dump text.
        """,
        inputSchema: %{
          type: "object",
          additionalProperties: false,
          required: ["dump_id"],
          properties: %{dump_id: %{type: "string", pattern: "^[A-Za-z0-9_-]{1,64}$"}}
        },
        callback: &run/1
      }
    ]
  end

  defp run(%{"dump_id" => id} = args)
       when map_size(args) == 1 and is_binary(id) and byte_size(id) in 1..64 do
    with true <- Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id),
         %{^id => path} when is_binary(path) <- Application.get_env(:cortex_ex, :crash_dumps, %{}),
         {:ok, report} <- CrashDump.read(path) do
      Jason.encode(report)
    else
      {:error, :invalid} -> {:error, "Unrecognized Erlang crash dump"}
      {:error, :timeout} -> {:error, "Crash dump analysis timed out"}
      _ -> {:error, "Crash dump unavailable"}
    end
  end

  defp run(_), do: {:error, "Expected only a configured dump_id"}
end
