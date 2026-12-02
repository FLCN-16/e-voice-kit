defmodule EVoiceKit.Signaling.SessionTest do
  use ExUnit.Case, async: true

  alias EVoiceKit.Auth.Token
  alias EVoiceKit.Compression.{BoundedDecoder, Envelope}
  alias EVoiceKit.Signaling.{Protocol, Session}

  describe "Full Signaling Lifecycle: ClientHello -> ClientReady -> JoinRoom -> PublishTrack" do
    test "completes negotiation and processes room messages with authenticated token" do
      {:ok, session} = Session.start_link()

      # 1. Send ClientHello
      client_hello = %{
        "type" => "client_hello",
        "protocol_version" => "1.0",
        "encoders" => ["none", "gzip"],
        "decoders" => ["none", "gzip"]
      }

      hello_payload = Jason.encode!(client_hello)

      hello_env = %Envelope{
        message_type: Protocol.msg_type(:client_hello),
        compressed: false,
        algorithm: :none,
        plain_length: byte_size(hello_payload),
        request_id: 1,
        payload: hello_payload
      }

      {:ok, hello_binary} = Envelope.encode(hello_env)
      assert {:ok, [server_hello_bin]} = Session.handle_frame(session, hello_binary)

      assert {:ok, server_hello_env} = Envelope.decode(server_hello_bin)
      assert server_hello_env.message_type == Protocol.msg_type(:server_hello)
      assert {:ok, server_hello_json} = BoundedDecoder.decode(server_hello_env, [])
      server_hello_data = Jason.decode!(server_hello_json)
      negotiation_id = server_hello_data["negotiation_id"]
      assert is_binary(negotiation_id)

      # 2. Send ClientReady
      client_ready = %{
        "type" => "client_ready",
        "negotiation_id" => negotiation_id
      }

      ready_payload = Jason.encode!(client_ready)

      ready_env = %Envelope{
        message_type: Protocol.msg_type(:client_ready),
        compressed: false,
        algorithm: :none,
        plain_length: byte_size(ready_payload),
        request_id: 2,
        payload: ready_payload
      }

      {:ok, ready_binary} = Envelope.encode(ready_env)
      assert {:ok, [server_ready_bin]} = Session.handle_frame(session, ready_binary)

      assert {:ok, server_ready_env} = Envelope.decode(server_ready_bin)
      assert server_ready_env.message_type == Protocol.msg_type(:server_ready)

      # 3. Join Room with cryptographic authentication token
      {:ok, token} =
        Token.generate(%{
          "room" => "test_conference",
          "identity" => "alice",
          "permissions" => %{
            "can_publish" => true,
            "can_subscribe" => true,
            "can_publish_data" => true
          }
        })

      join_req = %{
        "type" => "join_room",
        "room" => "test_conference",
        "identity" => "alice",
        "token" => token
      }

      join_payload = Jason.encode!(join_req)

      join_env = %Envelope{
        message_type: Protocol.msg_type(:join_room),
        compressed: false,
        algorithm: :none,
        plain_length: byte_size(join_payload),
        request_id: 3,
        payload: join_payload
      }

      {:ok, join_binary} = Envelope.encode(join_env)
      assert {:ok, [join_resp_bin]} = Session.handle_frame(session, join_binary)

      assert {:ok, join_resp_env} = Envelope.decode(join_resp_bin)
      assert join_resp_env.message_type == Protocol.msg_type(:join_room_response)
      assert {:ok, join_resp_json} = BoundedDecoder.decode(join_resp_env, [])
      join_data = Jason.decode!(join_resp_json)
      assert join_data["room"] == "test_conference"
      assert join_data["status"] == "joined"

      # 4. Ping / Pong
      ping = %{"type" => "ping", "timestamp" => 12345678}
      ping_payload = Jason.encode!(ping)

      ping_env = %Envelope{
        message_type: Protocol.msg_type(:ping),
        compressed: false,
        algorithm: :none,
        plain_length: byte_size(ping_payload),
        request_id: 4,
        payload: ping_payload
      }

      {:ok, ping_binary} = Envelope.encode(ping_env)
      assert {:ok, [pong_bin]} = Session.handle_frame(session, ping_binary)
      assert {:ok, pong_env} = Envelope.decode(pong_bin)
      assert pong_env.message_type == Protocol.msg_type(:pong)

      # 5. SDP Offer / Answer exchange
      dummy_offer = "v=0\r\no=- 12345 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=audio 5004 UDP/TLS/RTP/SAVPF 111\r\n"
      offer_req = %{"type" => "sdp_offer", "sdp" => dummy_offer}
      offer_payload = Jason.encode!(offer_req)

      offer_env = %Envelope{
        message_type: Protocol.msg_type(:sdp_offer),
        compressed: false,
        algorithm: :none,
        plain_length: byte_size(offer_payload),
        request_id: 5,
        payload: offer_payload
      }

      {:ok, offer_binary} = Envelope.encode(offer_env)
      # The deliberately incomplete SDP fixture must fail negotiation rather than
      # receiving a synthetic SDP answer that falsely reports a usable connection.
      assert {:error, :negotiation_failed, [error_bin]} = Session.handle_frame(session, offer_binary)
      assert {:ok, error_env} = Envelope.decode(error_bin)
      assert error_env.message_type == Protocol.msg_type(:error)

      # 6. Publish Track
      pub_req = %{"type" => "publish_track", "kind" => "audio", "source" => "microphone"}
      pub_payload = Jason.encode!(pub_req)

      pub_env = %Envelope{
        message_type: Protocol.msg_type(:publish_track),
        compressed: false,
        algorithm: :none,
        plain_length: byte_size(pub_payload),
        request_id: 6,
        payload: pub_payload
      }

      {:ok, pub_binary} = Envelope.encode(pub_env)
      assert {:ok, [pub_resp_bin]} = Session.handle_frame(session, pub_binary)
      assert {:ok, pub_resp_env} = Envelope.decode(pub_resp_bin)
      assert pub_resp_env.message_type == Protocol.msg_type(:track_published)
    end

    test "rejects unauthenticated join attempt" do
      {:ok, session} = Session.start_link()

      # Send hello and ready
      {:ok, hello_bin} =
        Envelope.encode(%Envelope{
          message_type: Protocol.msg_type(:client_hello),
          compressed: false,
          algorithm: :none,
          plain_length: 2,
          payload: "{}"
        })

      {:ok, [server_hello_bin]} = Session.handle_frame(session, hello_bin)
      {:ok, env} = Envelope.decode(server_hello_bin)
      {:ok, json} = BoundedDecoder.decode(env, [])
      neg_id = Jason.decode!(json)["negotiation_id"]

      {:ok, ready_bin} =
        Envelope.encode(%Envelope{
          message_type: Protocol.msg_type(:client_ready),
          compressed: false,
          algorithm: :none,
          plain_length: byte_size(neg_id),
          payload: Jason.encode!(%{"negotiation_id" => neg_id})
        })

      {:ok, _} = Session.handle_frame(session, ready_bin)

      # Try to join with missing or invalid token
      join_req = %{"type" => "join_room", "room" => "secure_room", "identity" => "hacker"}
      {:ok, join_bin} =
        Envelope.encode(%Envelope{
          message_type: Protocol.msg_type(:join_room),
          compressed: false,
          algorithm: :none,
          plain_length: 50,
          payload: Jason.encode!(join_req)
        })

      assert {:error, :unauthorized, [err_bin]} = Session.handle_frame(session, join_bin)
      assert {:ok, err_env} = Envelope.decode(err_bin)
      assert err_env.message_type == Protocol.msg_type(:error)
    end

    test "rejects compressed frame sent before negotiation completes" do
      {:ok, session} = Session.start_link()

      illegal_env = %Envelope{
        message_type: Protocol.msg_type(:join_room),
        compressed: true,
        algorithm: :gzip,
        plain_length: 50,
        request_id: 99,
        payload: <<1, 2, 3, 4>>
      }

      {:ok, bin} = Envelope.encode(illegal_env)
      assert {:error, :compressed_frame_before_negotiation_active, [error_bin]} = Session.handle_frame(session, bin)
      assert {:ok, error_env} = Envelope.decode(error_bin)
      assert error_env.message_type == Protocol.msg_type(:error)
    end
  end

  describe "server-initiated push wiring" do
    test "WebSocket.init wires itself as the transport so ICE candidates reach the client" do
      # Regression: WebSocket.init/1 must hand its own pid (the Bandit connection
      # process, here the test process) to the Session as transport_pid. Without
      # that wiring the Session defaults transport_pid to itself and every
      # server-initiated push (ICE candidates) is sent to itself and dropped.
      assert {:ok, %{session_pid: session}} = EVoiceKit.Signaling.WebSocket.init([])

      # 1. ClientHello / ServerHello
      hello = %{"type" => "client_hello", "protocol_version" => "1.0", "encoders" => ["none"], "decoders" => ["none"]}
      {:ok, [server_hello_bin]} = Session.handle_frame(session, envelope_encode(:client_hello, hello, 1))
      {:ok, server_hello_env} = Envelope.decode(server_hello_bin)
      {:ok, json} = BoundedDecoder.decode(server_hello_env, [])
      negotiation_id = Jason.decode!(json)["negotiation_id"]

      # 2. ClientReady
      ready = %{"type" => "client_ready", "negotiation_id" => negotiation_id}
      assert {:ok, [_ready_bin]} = Session.handle_frame(session, envelope_encode(:client_ready, ready, 2))

      # 3. Join Room -> session reaches :connected. Unique room so concurrent
      # async tests sharing "test_conference" cannot broadcast into this
      # session's transport.
      room = "ice_push_room_#{System.unique_integer([:positive])}"
      identity = "ice_push_#{System.unique_integer([:positive])}"

      {:ok, token} =
        Token.generate(%{
          "room" => room,
          "identity" => identity,
          "permissions" => %{"can_publish" => true, "can_subscribe" => true, "can_publish_data" => true}
        })

      join = %{"type" => "join_room", "room" => room, "identity" => identity, "token" => token}
      assert {:ok, [join_resp_bin]} = Session.handle_frame(session, envelope_encode(:join_room, join, 3))
      {:ok, join_env} = Envelope.decode(join_resp_bin)
      {:ok, join_json} = BoundedDecoder.decode(join_env, [])
      assert Jason.decode!(join_json)["status"] == "joined"

      # D4: the join itself broadcasts participant_joined back to this session;
      # drain pending pushes so the ICE assertion below sees the right frame.
      drain_pushes()

      # 4. Simulate PeerConnectionOwner emitting a local ICE candidate
      candidate = %{
        "candidate" => "candidate:1 1 2943448311 192.168.1.10 50000 typ host",
        "sdpMid" => "0",
        "sdpMLineIndex" => 0
      }

      send(session, {:local_ice_candidate, candidate})

      # The transport must receive the encoded push (this is the regression:
      # without the transport_pid wiring the session sent it to itself).
      assert_receive {:push_message, push_bin}, 1_000
      assert {:ok, push_env} = Envelope.decode(push_bin)
      assert push_env.message_type == Protocol.msg_type(:trickle_ice)
      {:ok, push_json} = BoundedDecoder.decode(push_env, [])
      push_data = Jason.decode!(push_json)
      assert push_data["candidate"] == candidate["candidate"]
    end

    test "relays coordinator room-state broadcasts to the transport as EVK1 frames (D4)" do
      assert {:ok, %{session_pid: session}} = EVoiceKit.Signaling.WebSocket.init([])

      room = "broadcast_room_#{System.unique_integer([:positive])}"
      identity = "relay_#{System.unique_integer([:positive])}"

      # 1-2. Negotiate to :signaling_ready
      hello = %{"type" => "client_hello", "protocol_version" => "1.0", "encoders" => ["none"], "decoders" => ["none"]}
      {:ok, [server_hello_bin]} = Session.handle_frame(session, envelope_encode(:client_hello, hello, 1))
      {:ok, server_hello_env} = Envelope.decode(server_hello_bin)
      {:ok, json} = BoundedDecoder.decode(server_hello_env, [])
      negotiation_id = Jason.decode!(json)["negotiation_id"]

      ready = %{"type" => "client_ready", "negotiation_id" => negotiation_id}
      assert {:ok, [_ready_bin]} = Session.handle_frame(session, envelope_encode(:client_ready, ready, 2))

      # 3. Join Room -> session reaches :connected
      {:ok, token} =
        Token.generate(%{
          "room" => room,
          "identity" => identity,
          "permissions" => %{"can_publish" => true, "can_subscribe" => true, "can_publish_data" => true}
        })

      join = %{"type" => "join_room", "room" => room, "identity" => identity, "token" => token}
      assert {:ok, [join_resp_bin]} = Session.handle_frame(session, envelope_encode(:join_room, join, 3))
      {:ok, join_env} = Envelope.decode(join_resp_bin)
      {:ok, join_json} = BoundedDecoder.decode(join_env, [])
      assert Jason.decode!(join_json)["status"] == "joined"

      # The coordinator's own participant_joined broadcast for this join may
      # already be in flight — drain whatever pushes arrived before asserting.
      drain_pushes()

      # 4. Simulate the RoomCoordinator broadcasting a room-state event
      broadcast_payload = %{
        "room" => room,
        "participant" => %{"identity" => "peer", "metadata" => %{"role" => "speaker"}}
      }

      send(session, {:room_broadcast, :participant_joined, broadcast_payload})

      assert_receive {:push_message, push_bin}, 1_000
      assert {:ok, push_env} = Envelope.decode(push_bin)
      assert push_env.message_type == Protocol.msg_type(:participant_joined)
      {:ok, push_json} = BoundedDecoder.decode(push_env, [])
      assert Jason.decode!(push_json) == broadcast_payload
    end

    test "drops room broadcasts reaching a session that is not connected" do
      assert {:ok, %{session_pid: session}} = EVoiceKit.Signaling.WebSocket.init([])

      send(session, {:room_broadcast, :participant_joined, %{"room" => "r", "participant" => %{"identity" => "x", "metadata" => %{}}}})

      refute_receive {:push_message, _}
    end
  end

  defp drain_pushes do
    receive do
      {:push_message, _} -> drain_pushes()
    after
      0 -> :ok
    end
  end

  defp envelope_encode(msg_name, payload_map, request_id) do
    payload = Jason.encode!(payload_map)

    {:ok, bin} =
      Envelope.encode(%Envelope{
        message_type: Protocol.msg_type(msg_name),
        compressed: false,
        algorithm: :none,
        plain_length: byte_size(payload),
        request_id: request_id,
        payload: payload
      })

    bin
  end
end
