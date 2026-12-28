defmodule CortexEx.MCP.ProjectModules do
  @moduledoc false
  # Modules of the host project: the current app, or every local app when Mix
  # runs from an umbrella root, where the project itself has no :app.

  # Dependencies are never included, not even path dependencies.
  def apps do
    case Mix.Project.apps_paths() do
      nil -> List.wrap(Mix.Project.config()[:app])
      paths -> paths |> Map.keys() |> Enum.sort()
    end
  end

  # Loads only the application specification. Nothing is started, and an app
  # that is not compiled does not hide the others.
  def modules(app) do
    Application.load(app)

    case :application.get_key(app, :modules) do
      {:ok, modules} -> modules
      :undefined -> []
    end
  end

  # Checks modules that are not loaded on disk. Loading every module of every
  # umbrella app would retain their code and could run @on_load callbacks.
  def exports?(module, function, arity) do
    if :code.is_loaded(module) do
      function_exported?(module, function, arity)
    else
      with path when is_list(path) and path != [] <- :code.which(module),
           {:ok, {_, [exports: exports]}} <- :beam_lib.chunks(path, [:exports]) do
        {function, arity} in exports
      else
        _ -> false
      end
    end
  end
end
