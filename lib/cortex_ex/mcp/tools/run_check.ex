defmodule CortexEx.MCP.Tools.RunCheck do
  @moduledoc false
  alias CortexEx.Diagnostics.Checks
  alias CortexEx.MCP.Tools.{Diagnose, Inspection}

  # Only explicitly listed inspection tools can be reached through run_check.
  @intrusive ~w(scheduler_time long_schedules)
  def intrusive?(check), do: check in @intrusive

  def tools, do: [tool(false)]

  def tool(intrusive) do
    names = if intrusive, do: Checks.names() ++ @intrusive, else: Checks.names()
    properties = Map.put(Diagnose.properties(), :check, %{type: "string", enum: names})

    properties =
      if intrusive, do: Map.merge(properties, Inspection.scheduler_properties()), else: properties

    description =
      "Run one local diagnostic without refreshing the full diagnose cache. Use quick and limit for passive checks."

    extra =
      if intrusive,
        do:
          " scheduler_time and long_schedules require reason and accept duration_ms. Only long_schedules accepts threshold_ms.",
        else: ""

    %{
      name: "run_check",
      access: :read,
      description: description <> extra,
      inputSchema: %{
        type: "object",
        additionalProperties: false,
        required: ["check"],
        properties: properties
      },
      callback: &passive/1
    }
  end

  defp passive(%{"check" => name} = args) do
    with true <- name in Checks.names(),
         {:ok, options} <- Diagnose.options(Map.delete(args, "check")) do
      Diagnose.exclusive(fn ->
        Checks.run(name, options.quick, options.limit) |> Jason.encode()
      end)
    else
      false -> {:error, "Unknown or unsupported check"}
      error -> error
    end
  rescue
    _ -> {:error, "Diagnostic check unavailable"}
  end

  defp passive(_), do: {:error, "Expected a check name"}
end
