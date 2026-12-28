defmodule CortexEx.TelemetryOperationsTest do
  use ExUnit.Case
  alias CortexEx.{RingBuffer, TelemetryTracker, TelemetryOperations, Prometheus}
  alias CortexEx.MCP.Tools

  setup do
    old =
      for k <- [:prometheus, :ecto_telemetry_prefixes],
          do: {k, Application.fetch_env(:cortex_ex, k)}

    TelemetryTracker.clear()

    on_exit(fn ->
      for {key, val} <- old do
        case val do
          {:ok, value} -> Application.put_env(:cortex_ex, key, value)
          :error -> Application.delete_env(:cortex_ex, key)
        end
      end

      TelemetryTracker.detach()
      TelemetryTracker.attach()
      TelemetryTracker.clear()
    end)
  end

  defp report(opts \\ %{}) do
    assert {:ok, json} = Tools.call("telemetry_metrics", Map.put(opts, "mode", "operations"))
    Jason.decode!(json)
  end

  defp duration(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  test "nearest ranks, status from conn, event filters and bounded window" do
    for i <- 1..100 do
      conn = %{Plug.Test.conn(:get, "/users/#{i}") | status: if(i == 1, do: 500, else: 200)}

      :telemetry.execute([:phoenix, :router_dispatch, :stop], %{duration: duration(i)}, %{
        route: "/users/:id",
        conn: conn
      })
    end

    :telemetry.execute([:phoenix, :router_dispatch, :exception], %{duration: duration(3)}, %{
      method: "GET",
      route: "/other",
      reason: "secret"
    })

    assert %{"operations" => [row], "omitted_operations" => 1, "retained_samples" => 101} =
             report(%{"limit" => 1})

    assert %{
             "kind" => "route",
             "operation" => "GET /users/:id",
             "p50_ms" => 50.0,
             "p95_ms" => 95.0,
             "p99_ms" => 99.0,
             "max_ms" => 100.0,
             "small_sample" => false,
             "errors" => 1,
             "count" => 100
           } = row

    assert [%{"small_sample" => true, "errors" => 1}] =
             report(%{"event" => "phoenix.router_dispatch.exception"})["operations"]

    :sys.replace_state(TelemetryTracker, fn state ->
      aged =
        for e <- RingBuffer.to_list(state.events),
            do: %{e | timestamp: DateTime.add(e.timestamp, -20, :second)}

      empty = RingBuffer.clear(state.events)
      %{state | events: aged |> Enum.reverse() |> Enum.reduce(empty, &RingBuffer.push(&2, &1))}
    end)

    assert report(%{"window_seconds" => 10})["empty"]
    refute report(%{"window_seconds" => 60})["empty"]
  end

  test "SQL shapes hide parameters and exclude idle time, custom Ecto prefixes are captured" do
    Application.put_env(:cortex_ex, :ecto_telemetry_prefixes, [[:shop, :repo]])
    TelemetryTracker.detach()
    TelemetryTracker.attach()

    for value <- ["'secret'", "42", "$1"] do
      :telemetry.execute(
        [:shop, :repo, :query],
        %{query_time: duration(2), queue_time: duration(1), idle_time: duration(1000)},
        %{
          query: "SELECT id FROM users WHERE id = " <> value,
          params: ["secret"],
          result: {:error, :timeout}
        }
      )
    end

    assert [
             %{
               "kind" => "query",
               "count" => 3,
               "errors" => 3,
               "max_ms" => 3.0,
               "operation" => key
             }
           ] = report()["operations"]

    assert key =~ ~r/^[a-f0-9]{16}$/
    refute inspect(TelemetryTracker.get_metrics()) =~ "secret"

    TelemetryTracker.record(
      [:ecto, :repo, :query],
      %{query_time: duration(1), idle_time: duration(1000)},
      %{query: "SELECT 1"}
    )

    assert [] == TelemetryTracker.get_slow_queries(100)
  end

  test "jobs and outbound HTTP exclude invalid timings, URLs and error bodies" do
    :telemetry.execute([:oban, :job, :exception], %{duration: duration(15)}, %{
      worker: "MyJob",
      args: %{token: "secret"}
    })

    for i <- 1..4 do
      :telemetry.execute([:finch, :request, :stop], %{duration: duration(1)}, %{
        request: %{method: "GET", path: "/secret/#{i}", private: %{cortex_operation: "catalog"}},
        result: {:ok, %{status: 404, body: "secret"}}
      })
    end

    for bad <- [-1, nil, "5"] do
      TelemetryTracker.record([:oban, :job, :stop], %{duration: bad}, %{worker: "invalid"})
    end

    assert [
             %{"operation" => "MyJob", "errors" => 1},
             %{"operation" => "GET catalog", "errors" => 4}
           ] = report()["operations"]

    refute inspect(TelemetryTracker.get_metrics("finch")) =~ "secret"
    refute inspect(report()) =~ "secret"
  end

  test "empty window, validation, permissions and unknown prefixes" do
    assert %{"empty" => true, "operations" => []} = report()
    unknown = "never_seen_#{System.unique_integer([:positive])}"
    assert report(%{"event" => unknown})["empty"]
    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end

    for opts <- [
          %{"window_seconds" => 0},
          %{"limit" => 101},
          %{"event" => 1},
          %{"mode" => "bogus"}
        ] do
      assert {:error, _} =
               Tools.call("telemetry_metrics", Map.merge(%{"mode" => "operations"}, opts))
    end

    assert {:error, {:forbidden, :read_data}} =
             Tools.call(
               "telemetry_metrics",
               %{"mode" => "operations"},
               {:member, %{write: false, read_data: false, intrusive: false}}
             )
  end

  test "only configured aliases produce bounded gauges, even outside the top operations" do
    aliases = Map.new(1..8, fn i -> {"job_#{i}", {:job, "Job#{i}"}} end)

    assert_raise ArgumentError, fn ->
      TelemetryOperations.validate!(Map.put(aliases, "extra", {:job, "X"}))
    end

    assert_raise ArgumentError, fn ->
      TelemetryOperations.validate!(%{"bad\nlabel" => {:job, "X"}})
    end

    for i <- 1..2010,
        do:
          TelemetryTracker.record([:oban, :job, :stop], %{duration: duration(i)}, %{
            worker: "Job#{i}"
          })

    for i <- 1..8,
        do:
          TelemetryTracker.record([:oban, :job, :stop], %{duration: duration(1)}, %{
            worker: "Job#{i}"
          })

    assert %{"buffer_capped" => true, "retained_samples" => 2000, "omitted_operations" => 1980} =
             report()

    sample = %{
      metrics: %{},
      at: DateTime.utc_now(),
      sampled_processes: 1,
      alerts: [],
      postgrex: %{pools: [], omitted: 0},
      rabbitmq: %{status: :disabled},
      broadway: %{status: :ok, pipelines: []}
    }

    cache = :ets.new(:test_cache, [])

    publish = fn ->
      Prometheus.publish(cache, sample, 0, 1000)
      [{:sample, _, body}] = :ets.lookup(cache, :sample)
      body
    end

    refute publish.() =~ "operation="
    Application.put_env(:cortex_ex, :prometheus, enabled: true, operations: aliases)
    body = publish.()
    assert length(Regex.scan(~r/^cortex_ex_operation_/m, body)) == 40
    assert body =~ ~s(cortex_ex_operation_duration_p95_seconds{operation="job_1"} 0.001)
    refute body =~ "Job"
    TelemetryTracker.clear()
    refute publish.() =~ "operation="
  end
end
