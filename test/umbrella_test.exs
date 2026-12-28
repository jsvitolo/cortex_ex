defmodule CortexEx.UmbrellaTest do
  # Mix project state, the code path and the working directory are global.
  use ExUnit.Case, async: false

  alias CortexEx.MCP.ProjectModules
  alias CortexEx.MCP.Tools.{Contexts, Routes}
  alias CortexEx.MCP.Tools.Ecto, as: EctoTools

  @apps %{
    cxu_api: """
    defmodule CxuApi.HealthController do
      def init(opts), do: opts
      def call(conn, _), do: conn
    end

    defmodule CxuApi.Router do
      use Phoenix.Router, helpers: false
      get "/health", CxuApi.HealthController, :show
    end

    defmodule CxuApi.Accounts do
      def list, do: []
    end

    defmodule CxuApi.Accounts.Query do
      def all, do: []
    end

    defmodule CxuApi.Filter do
      use Ecto.Schema
      @primary_key false
      embedded_schema do
        field :from, :date
      end
    end
    """,
    cxu_admin: """
    defmodule CxuAdmin.Router do
      use Phoenix.Router, helpers: false
      post "/admin/jobs", CxuApi.HealthController, :create
    end
    """,
    # No router. Starting it, or loading an unrelated module, would be visible.
    cxu_core: """
    defmodule CxuCore.Application do
      use Application
      def start(_, _), do: raise("must not start")
    end

    defmodule CxuCore.Billing do
      def charge(_), do: :ok
    end

    defmodule CxuCore.Comment do
      use Ecto.Schema
      schema "comments" do
        belongs_to :post, CxuCore.Post
      end
    end

    defmodule CxuCore.Post do
      use Ecto.Schema
      schema "posts" do
        field :title, :string
        belongs_to :author, CxuCore.Author
        has_many :comments, CxuCore.Comment
      end
    end

    defmodule CxuCore.Author do
      use Ecto.Schema
      schema "authors" do
        has_many :posts, CxuCore.Post
        has_many :comments, through: [:posts, :comments]
      end
    end

    defmodule CxuCore.Deep.Worker do
      def run, do: :ok
    end
    """,
    cxu_external: """
    defmodule CxuExternal.Router do
      use Phoenix.Router, helpers: false
      get "/external", CxuApi.HealthController, :show
    end

    defmodule CxuExternal.Record do
      use Ecto.Schema
      schema "external" do
      end
    end

    defmodule CxuExternal.Things do
      def list, do: []
    end
    """
  }

  setup_all do
    root = Path.join(System.tmp_dir!(), "cxu-#{System.unique_integer([:positive])}")
    built = for {app, source} <- @apps, do: {app, build(root, app, source)}

    # Listed by the umbrella, never compiled.
    mix_file(Path.join(root, "apps/cxu_pending"), "app: :cxu_pending, version: \"0.1.0\"")
    mix_file(root, "apps_path: \"apps\", version: \"0.1.0\"")

    on_exit(fn ->
      for {app, {ebin, modules}} <- built do
        Application.unload(app)
        Code.delete_path(ebin)
        Enum.each(modules, &unload/1)
      end

      File.rm_rf!(root)
    end)

    {:ok, root: root}
  end

  setup do
    for app <- Map.keys(@apps), do: Application.unload(app)
    unload(CxuCore.Deep.Worker)
    :ok
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)
  end

  defp build(root, app, source) do
    dir = if app == :cxu_external, do: "deps", else: "apps"
    path = Path.join([root, dir, to_string(app)])
    ebin = Path.join(path, "ebin")
    File.mkdir_p!(ebin)
    mix_file(path, "app: #{inspect(app)}, version: \"0.1.0\"")

    modules =
      for {module, beam} <- Code.compile_string(source) do
        File.write!(Path.join(ebin, "#{module}.beam"), beam)
        module
      end

    Enum.each(modules, &unload/1)
    props = [vsn: ~c"0.1.0", modules: modules, applications: [:kernel, :stdlib]]
    props = if app == :cxu_core, do: [{:mod, {CxuCore.Application, []}} | props], else: props
    spec = :io_lib.format(~c"~p.~n", [{:application, app, props}])
    File.write!(Path.join(ebin, "#{app}.app"), spec)
    Code.append_path(ebin)
    {ebin, modules}
  end

  defp mix_file(path, project) do
    File.mkdir_p!(path)
    name = "Cxu#{System.unique_integer([:positive])}.MixProject"

    File.write!(Path.join(path, "mix.exs"), """
    defmodule #{name} do
      use Mix.Project
      def project, do: [#{project}]
    end
    """)
  end

  # Mix.Project.in_project/4 adds an :app, which an umbrella root does not have.
  # Compiling mix.exs pushes the project exactly as the mix command does.
  defp in_project(path, fun) do
    File.cd!(path, fn ->
      Code.compile_file("mix.exs")

      try do
        fun.()
      after
        module = Mix.Project.get()
        Mix.Project.pop()
        unload(module)
      end
    end)
  end

  defp call(fun) do
    assert {:ok, json} = fun.(%{})
    Jason.decode!(json)
  end

  test "umbrella root covers every local app and nothing external", %{root: root} do
    in_project(root, fn ->
      assert Mix.Project.config()[:app] == nil
      assert ProjectModules.apps() == [:cxu_admin, :cxu_api, :cxu_core, :cxu_pending]
      assert ProjectModules.modules(:cxu_pending) == []

      assert [
               %{"method" => "POST", "path" => "/admin/jobs"},
               %{
                 "method" => "GET",
                 "path" => "/health",
                 "plug" => "CxuApi.HealthController",
                 "plug_opts" => ":show",
                 "pipe_through" => []
               } = health
             ] = call(&Routes.get_routes/1)

      assert Map.keys(health) == ~w(method path pipe_through plug plug_opts)

      contexts = call(&Contexts.get_contexts/1)
      names = Enum.map(contexts, & &1["module"])
      assert "CxuApi.Accounts" in names
      assert "CxuCore.Billing" in names
      refute "CxuApi.Accounts.Query" in names
      refute Enum.any?(names, &String.starts_with?(&1, "CxuExternal"))

      assert %{"functions" => ["list/0"], "function_count" => 1} =
               Enum.find(contexts, &(&1["module"] == "CxuApi.Accounts"))
    end)
  end

  test "discovery neither starts apps nor loads unrelated modules", %{root: root} do
    in_project(root, fn ->
      call(&Routes.get_routes/1)
      call(&Contexts.get_contexts/1)
      call(&EctoTools.ecto_schemas/1)
    end)

    started = for {app, _, _} <- Application.started_applications(), do: app
    refute Enum.any?(Map.keys(@apps), &(&1 in started))
    refute :code.is_loaded(CxuCore.Deep.Worker)
  end

  test "umbrella root lists the schemas of every local app", %{root: root} do
    in_project(root, fn ->
      schemas = call(&EctoTools.ecto_schemas/1)

      assert Enum.map(schemas, & &1["module"]) |> Enum.sort() ==
               ~w(CxuApi.Filter CxuCore.Author CxuCore.Comment CxuCore.Post)

      by_name = Map.new(schemas, &{&1["module"], &1})

      assert by_name["CxuApi.Filter"] == %{
               "module" => "CxuApi.Filter",
               "source" => nil,
               "primary_key" => [],
               "fields" => [%{"name" => "from", "type" => ":date"}],
               "associations" => []
             }

      assert %{"source" => "posts", "primary_key" => ["id"], "associations" => associations} =
               by_name["CxuCore.Post"]

      assert %{"name" => "author", "type" => "belongs_to", "related" => "CxuCore.Author"} in associations

      assert %{"name" => "comments", "type" => "has_many", "related" => "CxuCore.Comment"} in associations
    end)
  end

  test "through associations report the module they reach", %{root: root} do
    in_project(Path.join(root, "apps/cxu_core"), fn ->
      schemas = call(&EctoTools.ecto_schemas/1)
      assert length(schemas) == 3
      author = Enum.find(schemas, &(&1["module"] == "CxuCore.Author"))

      assert %{"name" => "comments", "type" => "has_many", "related" => "CxuCore.Comment"} in author[
               "associations"
             ]
    end)
  end

  test "a child app still reports only itself", %{root: root} do
    in_project(Path.join(root, "apps/cxu_api"), fn ->
      assert ProjectModules.apps() == [:cxu_api]
      assert [%{"path" => "/health"}] = call(&Routes.get_routes/1)
      assert [%{"module" => "CxuApi.Filter"}] = call(&EctoTools.ecto_schemas/1)
      names = Enum.map(call(&Contexts.get_contexts/1), & &1["module"])
      assert "CxuApi.Accounts" in names
      assert Enum.all?(names, &String.starts_with?(&1, "CxuApi."))
    end)
  end

  test "an app without a router keeps the previous error", %{root: root} do
    in_project(Path.join(root, "apps/cxu_core"), fn ->
      assert Routes.get_routes(%{}) == {:error, "No Phoenix routes found"}
    end)
  end

  test "an app without schemas keeps the previous error", %{root: root} do
    in_project(Path.join(root, "apps/cxu_admin"), fn ->
      assert EctoTools.ecto_schemas(%{}) == {:error, "No Ecto schemas found"}
    end)
  end

  test "a simple project uses its own app" do
    assert ProjectModules.apps() == [:cortex_ex]
    assert CortexEx.MCP.ProjectModules in ProjectModules.modules(:cortex_ex)
  end
end
