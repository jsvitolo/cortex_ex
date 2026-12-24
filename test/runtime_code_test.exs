defmodule CortexEx.RuntimeCodeTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  @reader {:member, %{read_data: false, write: false, intrusive: false}}

  defp call(tool, args) do
    assert {:ok, json} = Tools.call(tool, args, @reader)
    Jason.decode!(json)
  end

  defp version(dir, n) do
    file = Path.join(dir, "cx_runtime_fixture.erl")

    File.write!(file, """
    -module(cx_runtime_fixture).
    -export([hold/1,version/0]).
    hold(Parent) -> Parent ! ready, receive stop -> ok end.
    version() -> #{n}.
    """)

    {:ok, :cx_runtime_fixture, beam} = :compile.file(String.to_charlist(file), [:binary])
    beam
  end

  @tag tmp_dir: true
  test "old stack references are independent of BEAM status", %{tmp_dir: dir} do
    mod = :cx_runtime_fixture
    path = Path.join(dir, "cx_runtime_fixture.beam")
    first = version(dir, 1)
    second = version(dir, 2)
    File.write!(path, first)
    assert true = Code.prepend_path(dir)

    on_exit(fn ->
      :code.soft_purge(mod)
      :code.delete(mod)
      :code.soft_purge(mod)
      Code.delete_path(dir)
    end)

    assert {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), first)
    args = %{"module" => Atom.to_string(mod)}
    assert [%{"beam" => "matching", "old_code" => false}] = call("stale_code", args)["modules"]
    parent = self()
    {pid, ref} = spawn_monitor(fn -> apply(mod, :hold, [parent]) end)
    on_exit(fn -> send(pid, :stop) end)
    assert_receive :ready, 1000
    assert {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), second)
    target = inspect(pid)
    query = Map.put(args, "pid", target)

    assert [
             %{
               "beam" => "modified",
               "old_code" => true,
               "references" => %{"pids" => [^target], "checked" => 1}
             }
           ] = call("stale_code", query)["modules"]

    File.write!(path, second)

    assert [%{"beam" => "matching", "old_code" => true, "references" => %{"count" => 0}}] =
             call("stale_code", Map.put(args, "pid", inspect(self())))["modules"]

    File.write!(path, "invalid")
    assert [%{"beam" => "unavailable"}] = call("stale_code", query)["modules"]
    File.rm!(path)

    assert [%{"beam" => "missing", "references" => %{"pids" => [^target]}}] =
             call("stale_code", query)["modules"]

    assert apply(mod, :version, []) == 2
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
    assert {:error, _} = Tools.call("stale_code", query, @reader)
  end

  test "preloaded code and native functions expose metadata only" do
    assert [%{"beam" => "preloaded"}] = call("stale_code", %{"module" => ":zlib"})["modules"]

    assert [%{"module" => ":zlib", "functions" => functions}] =
             call("native_code", %{"module" => "zlib"})["modules"]

    assert "open_nif/0" in functions
    assert %{"total" => 0, "unavailable" => 0} = call("native_code", %{"module" => "Enum"})
    assert [_] = call("native_code", %{"limit" => 1})["modules"]
  end

  test "broad scan accounts for all modules and bounds findings" do
    result = call("stale_code", %{"limit" => 1})
    assert length(result["modules"]) <= 1
    assert Enum.sum(Map.values(result["beam_counts"])) == result["scanned"]
    assert Map.get(result["beam_counts"], "matching", 0) > 0
  end

  test "rejects invalid inputs without interning names" do
    name = "MissingModule#{System.unique_integer([:positive])}"

    for tool <- ~w(stale_code native_code),
        args <- [
          %{"module" => name},
          %{"limit" => 0},
          %{"limit" => 101},
          %{"pid" => "invalid"},
          %{"path" => "/tmp"},
          %{"module" => nil}
        ] do
      assert {:error, _} = Tools.call(tool, args, @reader)
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end
end
