defmodule CortexEx.PubSubDiagnoseTest do
  use ExUnit.Case
  alias CortexEx.MCP.Tools
  alias CortexEx.TelemetryTracker
  alias Phoenix.PubSub

  @reader {:member, %{read_data: false, write: false}}
  @data {:member, %{read_data: true, write: false}}
  @bus Shop.Bus

  setup do
    TelemetryTracker.clear()
    on_exit(&TelemetryTracker.clear/0)
    start_supervised!({PubSub, name: @bus, pool_size: 1}, id: @bus)
    :ok
  end

  defp subscribe(topic, mode) do
    parent = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           PubSub.subscribe(@bus, topic, metadata: "secret-metadata")
           send(parent, {:ready, self()})

           case mode do
             :blocked -> Process.sleep(:infinity)
             :healthy -> drain()
           end
         end},
        id: make_ref()
      )

    assert_receive {:ready, ^pid}, 1000
    pid
  end

  defp drain do
    receive do
      _ -> drain()
    end
  end

  defp report(extra \\ %{}) do
    args = Map.merge(%{"pubsub" => inspect(@bus), "sample_ms" => 50}, extra)
    assert {:ok, json} = Tools.call("pubsub_diagnose", args, @reader)
    refute json =~ "secret"
    Jason.decode!(json)
  end

  test "a blocked subscriber ranks above a popular healthy topic, without payloads" do
    pid = subscribe("secret:slow", :blocked)
    for _ <- 1..5, do: subscribe("secret:popular", :healthy)

    for _ <- 1..105 do
      :ok = PubSub.local_broadcast(@bus, "secret:slow", {:secret, "secret-message"})
    end

    for _ <- 1..10 do
      :ok = PubSub.local_broadcast(@bus, "secret:popular", {:secret, "secret-message"})
      :ok = CortexEx.PubSub.note_broadcast(@bus, "secret:popular")
    end

    assert [slow, popular] = report()["topics"]
    assert slow["suspected_slow"] == 1
    assert slow["observed_broadcasts"] == nil
    assert [subscriber] = slow["slow_subscribers"]
    assert subscriber["pid"] == inspect(pid)
    assert subscriber["mailbox"] == 105
    assert Process.info(pid, :message_queue_len) == {:message_queue_len, 105}
    assert popular["subscriber_count"] == 5
    assert popular["suspected_slow"] == 0
    assert popular["observed_broadcasts"] == 10
    assert popular["estimated_local_recipients"] == 50

    assert %{"topics" => [^slow], "coverage" => %{"omitted_topics" => 1}} =
             report(%{"limit" => 1})
  end

  test "shared mailboxes show growth without attributing messages to a specific topic" do
    PubSub.subscribe(@bus, "secret:first")
    PubSub.subscribe(@bus, "secret:second")
    parent = self()

    sender =
      Task.async(fn ->
        for _ <- 1..30 do
          Process.sleep(5)
          send(parent, :secret)
        end
      end)

    rows = report(%{"sample_ms" => 200})["topics"]
    Task.await(sender)
    assert length(rows) == 2

    for row <- rows do
      assert [%{"shared" => true, "delta" => delta}] = row["slow_subscribers"]
      assert delta >= 10
    end
  end

  test "raw topics require data access and aliases and counts are isolated by server" do
    start_supervised!({PubSub, name: Other.Bus, pool_size: 1}, id: Other.Bus)
    for server <- [@bus, Other.Bus], do: PubSub.subscribe(server, "secret:same")
    CortexEx.PubSub.note_broadcast(@bus, "secret:same")
    assert [a] = report()["topics"]
    assert [b] = report(%{"pubsub" => inspect(Other.Bus)})["topics"]
    assert a["topic_id"] != b["topic_id"]
    assert a["observed_broadcasts"] == 1
    assert b["observed_broadcasts"] == nil
    args = %{"pubsub" => inspect(@bus)}
    assert {:error, {:forbidden, :read_data}} = Tools.call("pubsub_topology", args, @reader)
    assert {:ok, json} = Tools.call("pubsub_topology", args, @data)
    assert [%{"topic" => "secret:same", "subscriber_count" => 1}] = Jason.decode!(json)
  end

  test "broadcast history is capped and clear does not manufacture a zero" do
    PubSub.subscribe(@bus, "secret:high-volume")
    for _ <- 1..2200, do: CortexEx.PubSub.note_broadcast(@bus, "secret:high-volume")

    assert %{
             "coverage" => %{"broadcast_buffer_capped" => true},
             "topics" => [%{"observed_broadcasts" => 2048}]
           } = report()

    TelemetryTracker.clear()
    assert [%{"observed_broadcasts" => nil}] = report()["topics"]
  end

  test "reports lost subscriptions and oversized topics without inventing delivery counts" do
    PubSub.subscribe(@bus, String.duplicate("x", 1025))
    CortexEx.PubSub.note_broadcast(@bus, "secret:gone")

    assert %{
             "coverage" => %{"excluded_long_subscriptions" => 1},
             "topics" => [
               %{
                 "subscriber_count" => 0,
                 "observed_broadcasts" => 1,
                 "estimated_local_recipients" => nil
               }
             ]
           } = report()
  end

  test "skips an oversized registry" do
    for i <- 1..10001, do: PubSub.subscribe(@bus, "secret:#{i}")
    assert %{"coverage" => %{"skipped_servers" => ["Shop.Bus"]}, "topics" => []} = report()
  end

  test "rejects invalid options, unknown servers and raw topic filters" do
    for args <- [
          [],
          %{"limit" => 51},
          %{"sample_ms" => 0},
          %{"window_seconds" => 3601},
          %{"topic" => "secret"},
          %{"pubsub" => "missing"}
        ] do
      assert {:error, _} = Tools.call("pubsub_diagnose", args, @reader)
    end
  end
end
