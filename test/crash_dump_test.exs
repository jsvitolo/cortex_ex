defmodule CortexEx.CrashDumpTest do
  use ExUnit.Case
  alias CortexEx.{Audit, Users}
  alias CortexEx.Diagnostics.CrashDump
  alias CortexEx.MCP.{Server, Tools}
  alias CortexEx.Users.Store.Memory
  import CortexEx.AuthCase, only: [identity: 1]
  @moduletag :tmp_dir
  @reader {:member, %{read_data: false, write: false, intrusive: true}}
  @data {:member, %{read_data: true, write: false, intrusive: false}}
  @args %{"dump_id" => "secret-id"}
  @header "=erl_crash_dump:0.5\nTue Dec 22 14:27:31 2026\n"
  @dump @header <>
          """
          Slogan: eheap_alloc: Cannot allocate 9876 bytes of memory (of type secret).
          =memory
          total: 8192
          processes: 512
          =proc:<0.1.0>
          Name: secret
          Message queue length: 137
          Memory: 500
          Stack+heap: 45
          =port:#Port<0.2>
          Queue: 307
          Input: 321
          =ets:<0.1.0>
          Name: secret
          Words: 10
          Objects: 3
          =proc_stack:<0.1.0>
          0xA:SReturn addr 0xF (gen_server:loop/5 + 4)
          0xA:SReturn addr 0xD (secret:secret/2 + 3)
          y0:secret
          =proc_messages:<0.1.0>
          password=secret
          Memory: 9000
          =proc_heap:<0.1.0>
          secret
          =env
          API_KEY=secret
          =end
          """

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "secret.dump")
    File.write!(path, @dump)
    put_config(:crash_dumps, %{"secret-id" => path})
    %{path: path}
  end

  defp put_config(key, value) do
    old = Application.fetch_env(:cortex_ex, key)
    Application.put_env(:cortex_ex, key, value)

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:cortex_ex, key, v)
        :error -> Application.delete_env(:cortex_ex, key)
      end
    end)
  end

  test "requires data access and returns only structured evidence and separate hypotheses" do
    refute Enum.any?(Tools.list_for(@reader), &(&1.name == "crash_dump"))
    assert {:error, {:forbidden, :read_data}} = Tools.call("crash_dump", @args, @reader)
    assert {:ok, json} = Tools.call("crash_dump", @args, @data)
    refute json =~ "secret"
    result = Jason.decode!(json)
    assert %{"complete" => true, "missing_sections" => []} = result["coverage"]
    evidence = result["evidence"]
    assert evidence["declared_cause"] == "allocation_failure"
    assert evidence["memory_bytes"]["total"] == 8192
    assert [%{"memory_bytes" => 500, "stack_heap_words" => 45}] = evidence["top"]["processes"]
    assert [%{"queue_length" => 137}] = evidence["top"]["mailboxes"]
    assert [%{"categories" => ["otp", "other"]}] = evidence["top"]["stacks"]
    assert [%{"objects" => 3, "words" => 10}] = evidence["top"]["ets"]
    assert [%{"queue_bytes" => 307}] = evidence["top"]["ports"]
    assert "check_slow_consumers" in result["hypotheses"]
    assert "check_memory_limits_and_allocator_pressure" in result["hypotheses"]
  end

  test "partial input, aborts, byte and time budgets are explicit", %{path: path} do
    truncated = @header <> "Slogan: secret\n=proc:<0.1.0>\nMemory: 42\n"
    File.write!(path, truncated)
    assert {:ok, r} = CrashDump.read(path)
    refute r.coverage.complete
    assert r.coverage.stop == :eof
    assert :memory in r.coverage.missing_sections
    assert r.evidence.declared_cause == :unclassified
    assert [%{memory_bytes: 42}] = r.evidence.top.processes
    File.write!(path, truncated <> "=abort:secret\n=end\n")
    assert {:ok, %{coverage: %{stop: :aborted}}} = CrashDump.read(path)
    limit = byte_size(truncated) - 2
    assert {:ok, r} = CrashDump.read(path, limit)
    assert %{stop: :byte_limit, bytes_read: ^limit} = r.coverage
    assert r.evidence.top.processes == []
    assert {:error, :timeout} = CrashDump.read(path, 1000, 0)
  end

  test "bounds rankings, skips long binary lines, accepts split CRLF records", %{path: path} do
    rows =
      for i <- 1..50,
          do: "=proc:<0.#{i}.0>\r\nMemory: #{i}\r\nMessage queue length: #{51 - i}\r\n"

    File.write!(path, [
      @header,
      "=binary:abc\n",
      :binary.copy(<<255>>, 32768 - byte_size(@header) - 16),
      "\n",
      rows,
      "=end"
    ])

    assert {:ok, r} = CrashDump.read(path)
    assert r.coverage.oversized_lines == 1
    assert r.coverage.complete
    assert r.evidence.counts.processes == 50
    assert Enum.map(r.evidence.top.processes, & &1.memory_bytes) == [50, 49, 48, 47, 46]
    assert hd(r.evidence.top.mailboxes).pid == "<0.1.0>"
  end

  test "does not interpret malformed identifiers, numbers or free text as report fields", %{
    path: path
  } do
    File.write!(
      path,
      @header <>
        """
        Slogan: no more index entries in atom_tab (max=100)
        =proc:<secret>
        Memory: 999
        =proc:<0.2.0>
        Memory: 9000 secret
        Message queue length: -1
        =port:secret
        Queue: 123
        =memory
        total: 999999999999999999999999999999999999999999
        =end
        """
    )

    assert {:ok, r} = CrashDump.read(path)
    assert r.evidence.declared_cause == :atom_limit
    assert r.evidence.counts.processes == 1
    assert r.evidence.counts.ports == 0
    assert r.evidence.memory_bytes == %{}
    assert r.evidence.top.processes == []
    assert r.evidence.top.mailboxes == []
    refute Jason.encode!(r) =~ "secret"
  end

  test "rejects invalid input, arbitrary paths and symlinks", %{path: path} do
    for args <- [
          %{},
          %{"dump_id" => path},
          %{"dump_id" => "../secret"},
          %{"dump_id" => "unknown"},
          Map.put(@args, "path", path)
        ] do
      assert {:error, msg} = Tools.call("crash_dump", args, @data)
      refute msg =~ "secret"
    end

    link = path <> ".link"
    File.ln_s!(path, link)
    assert {:error, :unavailable} = CrashDump.read(link)
    assert {:error, :unavailable} = CrashDump.read(Path.dirname(path))
    File.write!(path, "secret\n" <> @dump)
    assert {:error, :invalid} = CrashDump.read(path)
  end

  test "audit omits IDs and all supplied arguments on denial, error and success", %{path: path} do
    put_config(:store, Memory)
    Audit.flush()
    Memory.reset()
    Users.Cache.clear()
    on_exit(fn -> Users.Cache.clear() end)
    email = "dump-reader@example.org"
    {:ok, _} = Users.add_user(%{email: email}, "admin@example.org")

    call = fn args ->
      Server.handle_request(
        %{
          "method" => "tools/call",
          "id" => 1,
          "params" => %{"name" => "crash_dump", "arguments" => args}
        },
        identity(email)
      )
    end

    assert call.(@args)["result"]["isError"]
    {:ok, _} = Users.set_can_read_data(email, true, "admin@example.org")
    assert call.(Map.put(@args, "secret", path))["result"]["isError"]
    refute call.(@args)["result"]["isError"]
    Audit.flush()
    entries = Enum.filter(Memory.audits(), &(&1[:tool_name] == "crash_dump"))
    assert Enum.map(entries, & &1.result_status) == ~w(denied error ok)
    assert Enum.all?(entries, &(&1.args == %{}))
    refute inspect(entries) =~ "secret"
  end
end
