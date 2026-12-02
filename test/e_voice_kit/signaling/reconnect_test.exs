defmodule EVoiceKit.Signaling.ReconnectTest do
  # reconnect_window_ms is a global app env the coordinator reads at start —
  # these tests mutate it, so they cannot run concurrently.
  use ExUnit.Case, async: false

  alias EVoiceKit.Auth.Token
  alias EVoiceKit.Compression.{BoundedDecoder, Envelope}
  alias EVoiceKit.Rooms.{Registry, RoomCoordinator, RoomDynamicSupervisor}
  alias EVoiceKit.SFU.Router
  alias EVoiceKit.Signaling.{Protocol, Session}

  @moduledoc """
  D5: reconnect and goodbye semantics. Unclean transport death parks the
  participant in :reconnecting for a window; `resume` with the session's token
  reattaches inside it; expiry runs the full teardown; an explicit `goodbye`
  skips the window; and D1's empty-room timer never fires while a participant
  is held in the window.
  """

  # Recording transport: stands in for the Bandit WebSocket process. Server
  # pushes are recorded so tests can assert on them; the process can be killed
  # uncleanly to simulate a dropped socket.
  defmodule RecordingTransport do
    use GenServer

    def start_link, do: GenServer.start(__MODULE__, [])

    def pushes(pid), do: GenServer.call(pid, :pushes)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_info({:push_message, binary}, state), do: {:noreply, [binary | state]}
    def handle_info(_other, state), do: {:noreply, state}

    @impl true
    def handle_call(:pushes, _from, state), do: {:reply, Enum.reverse(state), state}
  end

  setup context do
    window = Map.get(context, :reconnect_window_ms, 1_000)
    Application.put_env(:e_voice_kit, :reconnect_window_ms, window)
    on_exit(fn -> Application.delete_env(:e_voice_kit, :reconnect_window_ms) end)

    :ok
  end

  describe "unclean drop and the reconnect window" do
    test "holds membership, tracks and subscriptions when the transport dies" do
      room = unique_room("reconnect_hold")
      alice = connect("alice", room)

      # Give alice a published track to prove it is held
      track_sid = publish_track(alice, "alice-audio")

      Process.exit(alice.transport, :kill)

      wait_until(fn -> not Process.alive?(alice.session) end, 2_000)

      {:ok, coord} = Registry.lookup("default", room)
      assert Process.alive?(coord)

      # Membership is held, not torn down — the participant is parked
      assert [participant] = RoomCoordinator.list_participants(coord)
      assert participant.participant_sid == alice.participant_sid
      assert participant.state == :reconnecting

      # Published track metadata survives the drop
      coord_state = :sys.get_state(coord, 5_000)
      assert Map.has_key?(coord_state.tracks, track_sid)

      # The room is not reaped while the window is open: no empty timer armed,
      # and a reconnect window timer is
      assert coord_state.empty_timer_ref == nil
      assert is_reference(coord_state.reconnect_timers[participant.participant_sid])
    end

    test "resume inside the window restores the participant and subscriptions" do
      room = unique_room("reconnect_resume")
      alice = connect("alice", room)
      bob = connect("bob", room)

      {:ok, coord} = Registry.lookup("default", room)
      router_pid = RoomCoordinator.get_router(coord)

      # Bob publishes; alice subscribes
      bob_track = publish_track(bob, "bob-audio")
      subscribe(alice, bob_track)

      # Unclean drop of alice's transport
      Process.exit(alice.transport, :kill)
      wait_until(fn -> not Process.alive?(alice.session) end, 2_000)

      # Alice reconnects on a fresh transport and resumes with her token
      resumed = resume("alice", room, alice.token)

      assert resumed["participant_id"] == alice.participant_sid
      assert resumed["room"] == room
      assert resumed["subscriptions"] == [bob_track]

      # Coordinator: alice back to :connected and attached to the NEW session
      # (bob is still in the room, so match alice by identity)
      participant = Enum.find(RoomCoordinator.list_participants(coord), &(&1.identity == "alice"))
      assert participant.participant_sid == alice.participant_sid
      assert participant.state == :connected
      assert participant.session_pid == resumed_session_pid(resumed)

      # Router: the held subscription now routes to the resumed session's fresh
      # peer connection (the old one died with the dropped transport)
      new_session_state = :sys.get_state(resumed_session_pid(resumed), 5_000)
      refute is_nil(new_session_state.peer_connection_pid)
      refute is_nil(new_session_state.pipeline_session_pid)

      {:ok, subs} = Router.get_subscriptions(router_pid, bob_track)
      down_track = Map.fetch!(subs, alice.participant_sid)
      assert down_track.sink_pid == new_session_state.peer_connection_pid
    end

    test "resume after the window expired is rejected" do
      room = unique_room("reconnect_expired")
      alice = connect("alice", room)

      Process.exit(alice.transport, :kill)

      # Window is 1s; expiry tears the membership down before the resume
      {:ok, coord} = Registry.lookup("default", room)
      wait_until(fn -> RoomCoordinator.list_participants(coord) == [] end, 3_000)

      resumed_session = Session.start_link(token: alice.token) |> elem(1)
      negotiate(resumed_session)

      assert {:error, :resume_failed, [error_bin]} =
               send_frame(resumed_session, frame(:resume, %{"token" => alice.token}, 5))

      {type, error_data} = decode_response(error_bin)
      assert type == Protocol.msg_type(:error)
      assert error_data["code"] == Protocol.error_code(:resume_failed)

      # The room stays empty — no ghost membership was resurrected
      assert RoomCoordinator.list_participants(coord) == []
    end

    test "window expiry runs the full teardown and emits participant_left" do
      test_pid = self()
      handler = "reconnect-expiry-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(handler, [:participant, :left], fn _event, _measurements, metadata, _ ->
          send(test_pid, {:participant_left, metadata})
        end, nil)

      on_exit(fn -> :telemetry.detach(handler) end)

      # Pre-create the room with a short D1 empty timeout so the post-teardown
      # reaping is observable too
      room = unique_room("reconnect_teardown")
      {:ok, coord} = RoomDynamicSupervisor.start_room(room, empty_timeout: 0.1)
      alice = connect("alice", room)

      Process.exit(alice.transport, :kill)

      # Window expiry removes the held membership and emits the event
      wait_until(fn -> RoomCoordinator.list_participants(coord) == [] end, 3_000)
      assert_receive {:participant_left, %{identity: "alice"}}, 2_000

      # D1 then reaps the room once the (short) empty timeout elapses
      wait_until(fn -> Registry.lookup("default", room) == {:error, :not_found} end, 2_000)
    end
  end

  describe "explicit goodbye" do
    @describetag reconnect_window_ms: 5_000

    test "skips the reconnect window and tears down immediately" do
      test_pid = self()
      handler = "reconnect-goodbye-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(handler, [:participant, :left], fn _event, _measurements, metadata, _ ->
          send(test_pid, {:participant_left, metadata})
        end, nil)

      on_exit(fn -> :telemetry.detach(handler) end)

      room = unique_room("reconnect_goodbye")
      alice = connect("alice", room)

      assert {:ok, [close_bin]} = send_frame(alice.session, frame(:goodbye, %{}, 7))

      {type, close_data} = decode_response(close_bin)
      assert type == Protocol.msg_type(:close)
      assert close_data["reason"] == "goodbye"
      assert close_data["close_code"] == Protocol.close_reason(:goodbye)

      # Removed immediately — no reconnecting hold survives the goodbye
      {:ok, coord} = Registry.lookup("default", room)
      assert RoomCoordinator.list_participants(coord) == []

      wait_until(
        fn ->
          :sys.get_state(coord, 5_000).empty_timer_ref != nil
        end,
        2_000
      )

      assert_receive {:participant_left, %{identity: "alice"}}, 2_000

      # The window is 5s: a held membership would still be visible long after
      # the immediate removal above
      Process.sleep(50)
      assert RoomCoordinator.list_participants(coord) == []
    end
  end

  describe "D1 interplay: empty timer vs reconnect window" do
    test "the empty-room timer does not fire while a participant is reconnecting" do
      room = unique_room("reconnect_d1")

      # Room's empty timeout (100ms) is far shorter than the reconnect window
      {:ok, coord} =
        RoomDynamicSupervisor.start_room(room, empty_timeout: 0.1, reconnect_window_ms: 1_000)

      alice = connect("alice", room)

      # Last participant drops uncleanly — exactly the spec's reap hazard
      Process.exit(alice.transport, :kill)
      wait_until(fn -> not Process.alive?(alice.session) end, 2_000)

      # Well past the room's empty timeout, the room must still be alive: the
      # reconnecting participant counts as present, so no empty timer is armed
      Process.sleep(300)
      assert Process.alive?(coord)
      assert Registry.lookup("default", room) == {:ok, coord}

      coord_state = :sys.get_state(coord, 5_000)
      assert map_size(coord_state.participants) == 1
      assert coord_state.empty_timer_ref == nil

      # After the window expires, D1 takes over: membership removed, then the
      # room reaped by the empty timer
      wait_until(fn -> RoomCoordinator.list_participants(coord) == [] end, 2_000)
      wait_until(fn -> Registry.lookup("default", room) == {:error, :not_found} end, 2_000)
    end

    test "an old client re-joining with join_room reattaches a held membership" do
      room = unique_room("reconnect_old_client")
      alice = connect("alice", room)

      Process.exit(alice.transport, :kill)
      wait_until(fn -> not Process.alive?(alice.session) end, 2_000)

      # Old client: no resume message — it just re-joins with join_room
      rejoined = connect("alice", room)

      {:ok, coord} = Registry.lookup("default", room)
      assert [participant] = RoomCoordinator.list_participants(coord)
      assert participant.participant_sid == alice.participant_sid
      assert participant.state == :connected
      assert participant.session_pid == rejoined.session
      assert :sys.get_state(coord, 5_000).reconnect_timers == %{}

      # The reattached membership still counts as present for D1
      coord_state = :sys.get_state(coord, 5_000)
      assert coord_state.empty_timer_ref == nil
    end
  end

  # --- Helpers ---

  defp unique_room(prefix) do
    "#{prefix}_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
  end

  defp token_for(identity, room) do
    {:ok, token} =
      Token.generate(%{
        "room" => room,
        "identity" => identity,
        "permissions" => %{
          "can_publish" => true,
          "can_subscribe" => true,
          "can_publish_data" => true
        }
      })

    token
  end

  # Full connect: recording transport + session + hello/ready negotiation + join
  defp connect(identity, room, opts \\ []) do
    token = Keyword.get(opts, :token) || token_for(identity, room)

    {:ok, transport} = RecordingTransport.start_link()
    {:ok, session} = Session.start_link(token: token, transport_pid: transport)

    negotiate(session)

    {:ok, [join_bin]} = send_frame(session, frame(:join_room, %{"token" => token}, 3))
    {type, join_data} = decode_response(join_bin)
    assert type == Protocol.msg_type(:join_room_response)
    assert join_data["status"] == "joined"

    %{
      identity: identity,
      room: room,
      token: token,
      transport: transport,
      session: session,
      participant_sid: join_data["participant_id"]
    }
  end

  # Fresh transport + session + hello/ready + resume, mirroring what a
  # reconnecting client does on a new socket
  defp resume(_identity, _room, token) do
    {:ok, transport} = RecordingTransport.start_link()
    {:ok, session} = Session.start_link(token: token, transport_pid: transport)
    negotiate(session)

    assert {:ok, [resumed_bin]} = send_frame(session, frame(:resume, %{"token" => token}, 5))
    {type, resumed_data} = decode_response(resumed_bin)
    assert type == Protocol.msg_type(:resumed)

    Map.put(resumed_data, "session_pid", session) |> Map.put(:transport, transport)
  end

  defp resumed_session_pid(resumed), do: resumed["session_pid"]

  defp negotiate(session) do
    {:ok, [hello_bin]} =
      send_frame(
        session,
        frame(:client_hello, %{
          "protocol_version" => "1.0",
          "encoders" => ["none"],
          "decoders" => ["none"]
        }, 1)
      )

    {hello_type, hello_data} = decode_response(hello_bin)
    assert hello_type == Protocol.msg_type(:server_hello)

    {:ok, [ready_bin]} =
      send_frame(session, frame(:client_ready, %{"negotiation_id" => hello_data["negotiation_id"]}, 2))

    {ready_type, _} = decode_response(ready_bin)
    assert ready_type == Protocol.msg_type(:server_ready)

    :ok
  end

  defp publish_track(conn, source) do
    assert {:ok, [pub_bin]} = send_frame(conn.session, frame(:publish_track, %{"kind" => "audio", "source" => source}, 6))

    {type, pub_data} = decode_response(pub_bin)
    assert type == Protocol.msg_type(:track_published)
    pub_data["track_sid"]
  end

  defp subscribe(conn, track_sid) do
    assert {:ok, [sub_bin]} =
             send_frame(conn.session, frame(:subscribe_track, %{"track_sid" => track_sid}, 7))

    {type, _sub_data} = decode_response(sub_bin)
    assert type == Protocol.msg_type(:track_subscribed)
    :ok
  end

  defp send_frame(session, binary) do
    case Session.handle_frame(session, binary) do
      {:ok, responses} -> {:ok, responses}
      {:error, reason, responses} -> {:error, reason, responses}
    end
  end

  defp frame(type, payload \\ %{}, request_id \\ 0) do
    payload_bin = Jason.encode!(payload)

    env = %Envelope{
      message_type: Protocol.msg_type(type),
      compressed: false,
      algorithm: :none,
      plain_length: byte_size(payload_bin),
      request_id: request_id,
      payload: payload_bin
    }

    {:ok, binary} = Envelope.encode(env)
    binary
  end

  defp decode_response(binary) do
    {:ok, env} = Envelope.decode(binary)
    {:ok, json} = BoundedDecoder.decode(env, [])
    {env.message_type, Jason.decode!(json)}
  end

  defp wait_until(fun, timeout, started_at \\ nil) do
    started_at = started_at || System.monotonic_time(:millisecond)

    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) - started_at > timeout do
        flunk("condition not met within #{timeout}ms")
      end

      Process.sleep(10)
      wait_until(fun, timeout, started_at)
    end
  end
end
