defmodule CortexEx.ModuleCodeTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools

  @reader {:member, %{read_data: false, write: false, intrusive: false}}
  @data {:member, %{read_data: true, write: false, intrusive: false}}

  defp call(args) do
    assert {:ok, json} = Tools.call("module_code", args, @data)
    refute json =~ "private-literal"
    refute json =~ "secret-dir"
    Jason.decode!(json)
  end

  @tag tmp_dir: true
  test "matches definitions and kept macro locations only for matching code", %{tmp_dir: dir} do
    options = Code.compiler_options(debug_info: true, docs: true)
    on_exit(fn -> Code.compiler_options(options) end)
    assert true = Code.prepend_path(dir)

    on_exit(fn ->
      for m <- [CxOriginFixture, CxOriginGenerator] do
        :code.delete(m)
        :code.soft_purge(m)
      end

      Code.delete_path(dir)
    end)

    Code.compile_string(
      """
      defmodule CxOriginGenerator do
        defmacro make do
          quote generated: true, location: :keep do
            def auto(value), do: value
          end
        end
      end
      """,
      "secret-dir/generator.ex"
    )

    source = """
    defmodule CxOriginFixture do
      require CxOriginGenerator
      CxOriginGenerator.make()
      def manual(), do: manual("private-literal")
      defp manual(value), do: value
    end
    """

    [{mod, other}] =
      Code.compile_string(
        String.replace(source, "private-literal", "other"),
        "secret-dir/worker.ex"
      )

    :code.delete(mod)
    :code.soft_purge(mod)
    [{^mod, beam}] = Code.compile_string(source, "secret-dir/worker.ex")
    path = Path.join(dir, Atom.to_string(mod) <> ".beam")
    File.write!(path, beam)
    args = %{"module" => "CxOriginFixture"}

    assert %{"debug_info" => "available", "total" => 3, "definitions" => [_]} =
             call(Map.put(args, "limit", 1))

    assert [
             %{
               "kind" => "def",
               "file" => "worker.ex",
               "line" => 4,
               "generated" => false,
               "context" => nil
             },
             %{"kind" => "defp", "arity" => 1}
           ] = call(Map.put(args, "function", "manual"))["definitions"]

    assert [
             %{
               "line" => 3,
               "generated" => true,
               "context" => "CxOriginGenerator",
               "location" => %{"file" => "generator.ex", "line" => 4}
             }
           ] = call(Map.put(args, "function", "auto"))["definitions"]

    selector = Map.merge(args, %{"function" => "manual", "arity" => 0})
    assert [%{"kind" => "def", "arity" => 0}] = call(selector)["definitions"]

    {:ok, ^mod, chunks} = :beam_lib.all_chunks(beam)

    docs =
      {:docs_v1, 1, :elixir, "text/markdown", :none, %{},
       [{{:function, :manual, 0}, 2, [], :none, %{source_annos: [{4, 7}]}}]}

    partial =
      chunks
      |> List.keystore(~c"Dbgi", 0, {~c"Dbgi", <<"invalid">>})
      |> List.keystore(~c"Docs", 0, {~c"Docs", :erlang.term_to_binary(docs)})

    {:ok, partial_beam} = :beam_lib.build_module(partial)
    File.write!(path, partial_beam)

    assert %{
             "debug_info" => "docs_only",
             "definitions" => [%{"file" => "worker.ex", "line" => 4}]
           } = call(selector)

    {:ok, stripped} = :beam_lib.build_module(List.keydelete(chunks, ~c"Dbgi", 0))
    File.write!(path, stripped)
    assert %{"debug_info" => "missing", "definitions" => [%{"kind" => "export"}]} = call(selector)
    File.write!(path, other)

    assert %{"debug_info" => "code_mismatch", "definitions" => [%{"kind" => "export"}]} =
             call(selector)

    File.rm!(path)
    assert %{"debug_info" => "beam_unavailable"} = call(selector)
  end

  test "requires data access and validates all selectors without creating atoms" do
    assert {:error, {:forbidden, :read_data}} = Tools.call("module_code", %{}, @reader)
    name = "UnknownModule#{System.unique_integer([:positive])}"

    for args <- [
          %{},
          %{"module" => name},
          %{"module" => "Enum", "arity" => 1},
          %{"module" => "Enum", "function" => "map", "arity" => 256},
          %{"module" => "Enum", "function" => nil},
          %{"module" => "Enum", "limit" => 101},
          %{"module" => "Enum", "path" => "/tmp"}
        ] do
      assert {:error, _} = Tools.call("module_code", args, @data)
    end

    assert %{"definitions" => []} = call(%{"module" => "Enum", "function" => name})
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end
end
