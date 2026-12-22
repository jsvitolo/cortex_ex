defmodule CortexEx.RedactTest do
  use ExUnit.Case

  alias CortexEx.MCP.Tools
  alias CortexEx.Redact

  defmodule Creds do
    defstruct [:user, :password]
  end

  test "values under sensitive keys are replaced at any depth" do
    term = %{
      "user" => "ana",
      "API_Token" => "t1",
      nested: [db: [password: "p1", host: "h"], list: [%{session_cookie: "c1"}]],
      creds: %Creds{user: "u", password: "p2"},
      row: {"secret_key", "s1"},
      record: {:state, %{private_key: "k1"}, 3}
    }

    redacted = Redact.term(term)
    text = inspect(redacted)

    for secret <- ~w(t1 p1 c1 p2 s1 k1), do: refute(text =~ secret)
    assert redacted["user"] == "ana"
    assert redacted.nested[:db][:host] == "h"
    assert %Creds{user: "u", password: "[FILTERED]"} = redacted.creds
    assert {:state, _, 3} = redacted.record
  end

  test "neutral keys are kept, and extra patterns come from config" do
    assert %{cache_key: 1, ssn: "123"} = Redact.term(%{cache_key: 1, ssn: "123"})

    Application.put_env(:cortex_ex, :redact_keys, ["SSN"])
    on_exit(fn -> Application.delete_env(:cortex_ex, :redact_keys) end)

    assert %{ssn: "[FILTERED]"} = Redact.term(%{ssn: "123"})
  end

  test "genserver_state and ets_lookup redact before returning" do
    {:ok, agent} =
      Agent.start_link(fn -> %{password: "hunter2", name: "x"} end, name: :redact_probe)

    on_exit(fn -> Process.alive?(agent) && Agent.stop(agent) end)

    assert {:ok, state} = Tools.call("genserver_state", %{"name" => "redact_probe"})
    refute state =~ "hunter2"
    assert state =~ "[FILTERED]"

    :ets.new(:redact_table, [:named_table, :public])
    :ets.insert(:redact_table, {"k", %{token: "abc123"}})

    assert {:ok, rows} = Tools.call("ets_lookup", %{"table" => "redact_table", "key" => "k"})
    refute rows =~ "abc123"
  end
end
