defmodule CortexEx.EctoDiagnoseTest do
  use ExUnit.Case
  alias CortexEx.{RequestTracker, TelemetryTracker}
  alias CortexEx.MCP.Tools
  @reader {:member, %{read_data: false, write: false}}
  @data {:member, %{read_data: true, write: false}}

  setup do
    RequestTracker.clear_requests()
    TelemetryTracker.clear()

    on_exit(fn ->
      RequestTracker.clear_requests()
      TelemetryTracker.clear()
    end)
  end

  defp request(fun) do
    conn =
      Plug.Test.conn(:get, "/private/123")
      |> Plug.Conn.put_resp_header("x-request-id", "reused")
      |> RequestTracker.Plug.call([])

    id = RequestTracker.Plug.current_id()
    fun.()
    Plug.Conn.send_resp(conn, 200, "")
    assert RequestTracker.Plug.current_id() == nil
    assert RequestTracker.get_request_detail(id).id == id
    id
  end

  defp query(sql, repo \\ Demo.Repo) do
    ms = System.convert_time_unit(1, :millisecond, :native)

    :telemetry.execute(
      [:ecto, :repo, :query],
      %{query_time: 2 * ms, queue_time: ms, idle_time: 500 * ms},
      %{
        query: sql,
        repo: repo,
        params: ["secret"],
        cast_params: ["secret"],
        result: {:ok, ["secret"]},
        options: [user: "secret"]
      }
    )
  end

  defp report(args \\ %{}) do
    assert {:ok, json} = Tools.call("ecto_diagnose", args, @data)
    for value <- ["secret", "private", "SELECT", "reused", "$1"], do: refute(json =~ value)
    Jason.decode!(json)
  end

  test "same caller and repeated HTTP id never combine separate requests or repos" do
    sql = "SELECT * FROM users WHERE id = $1"

    ids =
      for _ <- 1..2 do
        request(fn ->
          query(sql)
          query(sql)
          query(sql, Other.Repo)
        end)
      end

    assert length(Enum.uniq(ids)) == 2
    assert %{"possible_n_plus_one" => 0, "requests" => 2, "groups" => groups} = report()
    assert length(groups) == 4

    assert %{"possible_n_plus_one" => 1, "matched_queries" => 3, "omitted_groups" => 1} =
             report(%{"request_id" => hd(ids), "min_repetitions" => 2, "limit" => 1})

    # Entries live in a private table, so read them from inside the tracker.
    parent = self()

    :sys.replace_state(TelemetryTracker, fn state ->
      send(parent, {:stored, CortexEx.RingBuffer.to_list(state.events)})
      state
    end)

    assert_receive {:stored, [_ | _] = stored}
    refute inspect(stored) =~ "secret"
  end

  test "normalizes repeated SELECTs and separates pool wait from execution and idle time" do
    id =
      request(fn ->
        for v <- ["1", "'literal'", "$1"], do: query("SELECT * FROM users WHERE id = " <> v)
      end)

    assert [
             %{
               "request_id" => ^id,
               "possible_n_plus_one" => true,
               "count" => 3,
               "query_ms" => 6.0,
               "queue_ms" => 3.0,
               "fingerprint" => fp
             }
           ] = report()["groups"]

    assert fp =~ ~r/^[a-f0-9]{16}$/
    RequestTracker.clear_requests()

    assert %{
             "groups" => [],
             "unlinked_in_window" => 3,
             "unlinked_groups" => [
               %{"count" => 3, "possible_n_plus_one" => false, "request_id" => nil}
             ]
           } = report()

    assert report(%{"request_id" => id})["unlinked_groups"] == []
  end

  test "no N+1 for writes, unknown statements, failures or unlinked queries" do
    request(fn ->
      for _ <- 1..3 do
        query("UPDATE users SET name = $1")
        query(String.duplicate("x", 8193))

        TelemetryTracker.record([:ecto, :repo, :query], %{total_time: 100}, %{
          query: "SELECT 1",
          result: {:error, "secret"}
        })
      end

      assert report()["groups"] == []
      Task.async(fn -> query("SELECT 1") end) |> Task.await()
    end)

    query("SELECT 1")

    assert %{
             "unlinked_in_window" => 2,
             "unknown_fingerprints" => 3,
             "possible_n_plus_one" => 0,
             "groups" => groups
           } = report()

    assert Enum.any?(groups, &(&1["errors"] == 3 and is_nil(&1["queue_ms"])))
  end

  test "requires data access and validates options" do
    assert {:error, {:forbidden, :read_data}} = Tools.call("ecto_diagnose", %{}, @reader)

    for args <- [
          [],
          %{"limit" => 101},
          %{"min_repetitions" => 1},
          %{"window_seconds" => 0},
          %{"sql" => "SELECT 1"},
          %{"request_id" => "reused"}
        ] do
      assert {:error, _} = Tools.call("ecto_diagnose", args, @data)
    end
  end

  if System.get_env("CORTEX_TEST_POSTGRES_URL") do
    defmodule Repo do
      use Ecto.Repo, otp_app: :cortex_ex, adapter: Ecto.Adapters.Postgres
    end

    defmodule Item do
      use Ecto.Schema

      schema "cx_items" do
        field(:parent_id, :integer)
      end
    end

    defmodule Parent do
      use Ecto.Schema

      schema "cx_parents" do
        has_many(:items, Item)
      end
    end

    test "real Ecto loop triggers a candidate while batched preload does not" do
      prefix = [:cx_test, :repo]
      old = Application.fetch_env(:cortex_ex, :ecto_telemetry_prefixes)

      on_exit(fn ->
        case old do
          :error -> Application.delete_env(:cortex_ex, :ecto_telemetry_prefixes)
          {:ok, v} -> Application.put_env(:cortex_ex, :ecto_telemetry_prefixes, v)
        end

        TelemetryTracker.detach()
        TelemetryTracker.attach()
      end)

      Application.put_env(:cortex_ex, :ecto_telemetry_prefixes, [prefix])
      TelemetryTracker.detach()
      TelemetryTracker.attach()

      start_supervised!(
        {Repo,
         url: System.fetch_env!("CORTEX_TEST_POSTGRES_URL"), telemetry_prefix: prefix, log: false}
      )

      Repo.transaction(fn ->
        Repo.query!("CREATE TEMP TABLE cx_parents (id integer PRIMARY KEY) ON COMMIT DROP")

        Repo.query!(
          "CREATE TEMP TABLE cx_items (id integer PRIMARY KEY,parent_id integer) ON COMMIT DROP"
        )

        Repo.query!("INSERT INTO cx_parents VALUES (1),(2),(3),(4)")
        Repo.query!("INSERT INTO cx_items SELECT id,id FROM cx_parents")
        TelemetryTracker.clear()

        loop =
          request(fn ->
            for p <- Repo.all(Parent), do: Repo.all(Ecto.assoc(p, :items))
          end)

        batch = request(fn -> Repo.all(Parent) |> Repo.preload(:items) end)

        assert %{"matched_queries" => 5, "possible_n_plus_one" => 1} =
                 report(%{"request_id" => loop})

        assert %{"matched_queries" => 2, "possible_n_plus_one" => 0} =
                 report(%{"request_id" => batch})
      end)
    end
  end
end
