defmodule EVoiceKit.TelemetryTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias EVoiceKit.Rooms.RoomCoordinator
  alias EVoiceKit.SFU.{Router, UpTrack}

  @events [
    [:room, :started],
    [:room, :terminated],
    [:participant, :joined],
    [:participant, :left],
    [:sfu, :packet_dropped],
    [:queue, :drop],
    [:webhook, :rejected],
    [:client, :error]
  ]

  setup do
    test_pid = self()
    handler_id = "evk-telemetry-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(handler_id, @events, fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry_event, event, measurements, metadata})
      end, nil)

    on_exit(fn -> :telemetry.detach(handler_id) end)

    room_name = "telemetry_room_#{:crypto.strong_rand_bytes(4) |> Base.encode16()}"

    %{room_name: room_name}
  end

  describe "room lifecycle events" do
    test "room.started fires on coordinator start with room metadata", %{room_name: room_name} do
      {:ok, pid} = GenServer.start_link(RoomCoordinator, {room_name, [tenant_id: "test-tenant"]})
      stop_in_on_exit(pid)

      assert_receive {:telemetry_event, [:room, :started], %{count: 1}, metadata}, 1_000
      assert metadata.room == room_name
      assert metadata.tenant_id == "test-tenant"
      assert is_binary(metadata.room_sid)
    end

    test "room.terminated fires on clean stop", %{room_name: room_name} do
      {:ok, pid} = GenServer.start_link(RoomCoordinator, {room_name, []})

      :ok = GenServer.stop(pid, :normal)

      assert_receive {:telemetry_event, [:room, :terminated], %{count: 1}, metadata}, 1_000
      assert metadata.room == room_name
      assert metadata.reason == :normal
    end
  end

  describe "participant events" do
    setup %{room_name: room_name} do
      {:ok, pid} = GenServer.start_link(RoomCoordinator, {room_name, []})
      stop_in_on_exit(pid)

      %{coordinator: pid}
    end

    test "participant.joined fires with participant count measurement", %{coordinator: coord, room_name: room_name} do
      {:ok, participant} = RoomCoordinator.join_participant(coord, "alice")

      assert_receive {:telemetry_event, [:participant, :joined], measurements, metadata}, 1_000
      assert measurements == %{participants: 1}
      assert metadata.room == room_name
      assert metadata.identity == "alice"
      assert metadata.participant_sid == participant.participant_sid
    end

    test "idempotent re-join does not emit a second joined event", %{coordinator: coord} do
      {:ok, _} = RoomCoordinator.join_participant(coord, "alice")
      assert_receive {:telemetry_event, [:participant, :joined], _, _}

      {:ok, _} = RoomCoordinator.join_participant(coord, "alice")

      refute_receive {:telemetry_event, [:participant, :joined], _, _}
    end

    test "participant.left fires with remaining participant count", %{coordinator: coord, room_name: room_name} do
      {:ok, alice} = RoomCoordinator.join_participant(coord, "alice")
      {:ok, bob} = RoomCoordinator.join_participant(coord, "bob")

      :ok = RoomCoordinator.leave_participant(coord, alice.participant_sid)

      assert_receive {:telemetry_event, [:participant, :left], %{participants: 1}, metadata}, 1_000
      assert metadata.room == room_name
      assert metadata.identity == "alice"
      assert metadata.participant_sid == alice.participant_sid
      assert bob.identity == "bob"
    end
  end

  describe "sfu.packet_dropped" do
    test "fires when a slow subscriber's queue exceeds the bound" do
      {:ok, router} = Router.start_link()

      track_sid = "TR_test_slow_subscriber"
      up_track = UpTrack.new(track_sid, "publisher", kind: :audio, codec: :pcmu, clock_rate: 8000, ssrc: 0, payload_type: 111)
      :ok = Router.register_up_track(router, up_track)

      # A sink process that never reads its mailbox, flooded past the 500-message bound
      sink =
        spawn(fn ->
          receive do
          after
            5_000 -> :ok
          end
        end)

      for i <- 1..501, do: send(sink, {:filler, i})
      wait_for_queue_depth(sink, 500)

      {:ok, _} = Router.subscribe(router, "subscriber-1", track_sid, sink)

      Router.forward_packet(router, track_sid, <<1, 2, 3, 4>>)

      assert_receive {:telemetry_event, [:sfu, :packet_dropped], measurements, metadata}, 1_000
      assert measurements.count == 1
      assert measurements.queue_len > 500
      assert metadata.track_sid == track_sid
      assert metadata.subscriber_sid == "subscriber-1"
      assert metadata.reason == :slow_subscriber
    end
  end

  describe "helper-emitted events" do
    test "queue.drop carries named measurements and metadata" do
      EVoiceKit.Telemetry.queue_drop(%{queue: :stt_client, direction: :inbound})

      assert_receive {:telemetry_event, [:queue, :drop], %{count: 1}, metadata}
      assert metadata.queue == :stt_client
      assert metadata.direction == :inbound
    end

    test "webhook.rejected carries route and reason" do
      EVoiceKit.Telemetry.webhook_rejected(%{route: "/webhooks/twilio/status", reason: :invalid_signature})

      assert_receive {:telemetry_event, [:webhook, :rejected], %{count: 1}, metadata}
      assert metadata.route == "/webhooks/twilio/status"
      assert metadata.reason == :invalid_signature
    end

    test "client.error carries kind, call_id and reason" do
      EVoiceKit.Telemetry.client_error(:stt, %{call_id: "call_123", reason: "start_failed"})

      assert_receive {:telemetry_event, [:client, :error], %{count: 1}, metadata}
      assert metadata.kind == :stt
      assert metadata.call_id == "call_123"
      assert metadata.reason == "start_failed"
    end
  end

  describe "webhook.rejected on the live rejection path" do
    test "token-issuer 401 emits webhook.rejected" do
      # No EVK_TOKEN_ISSUER_KEY configured in test env, so the request is unauthorized
      conn =
        conn(:post, "/rtc/v1/token", Jason.encode!(%{"tenant_id" => "t", "room" => "r", "identity" => "i"}))
        |> put_req_header("content-type", "application/json")
        |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401

      assert_receive {:telemetry_event, [:webhook, :rejected], %{count: 1}, metadata}, 1_000
      assert metadata.route == "/rtc/v1/token"
      assert metadata.reason == :issuer_unauthorized
    end
  end

  # Race-free cleanup: the coordinator may exit between the alive check and the
  # stop (its :DOWN-driven teardown or another test's leave), so any exit is fine.
  defp stop_in_on_exit(pid) do
    on_exit(fn ->
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  defp wait_for_queue_depth(pid, min_len) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len > min_len ->
        :ok

      _ ->
        Process.sleep(10)
        wait_for_queue_depth(pid, min_len)
    end
  end
end
