defmodule CortexEx.Diagnostics.Bounded do
  @moduledoc false

  # Confine transient runtime metadata to a short-lived, heap-limited process.
  # Collectors must only return sanitized results.
  def run(fun) do
    parent = self()
    tag = make_ref()

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          result =
            try do
              fun.()
            catch
              _, _ -> %{status: :unsupported}
            end

          send(parent, {tag, result})
        end,
        [:monitor, {:max_heap_size, %{size: 750_000, kill: true, error_logger: false}}]
      )

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, _, _, _} ->
        %{status: :interrupted}
    after
      250 ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        %{status: :timeout}
    end
  end
end
