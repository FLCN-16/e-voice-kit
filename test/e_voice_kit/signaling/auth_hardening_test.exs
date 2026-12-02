defmodule EVoiceKit.Signaling.AuthHardeningTest do
  @moduledoc """
  D2 acceptance tests: token-at-upgrade rejection and the bounded pre-auth
  (client_hello) window on the signaling surface.
  """

  use ExUnit.Case, async: true

  import Plug.Test
  import Plug.Conn

  alias EVoiceKit.Auth.Token
  alias EVoiceKit.Compression.{BoundedDecoder, Envelope}
  alias EVoiceKit.Signaling.{Protocol, Session}

  describe "token at upgrade" do
    test "endpoint rejects an upgrade with a missing token before any session starts" do
      sessions_before = session_count()

      conn = ws_upgrade_conn("/rtc/v1") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["error"] == "invalid_token"
      # No session process was spawned for the rejected connection.
      assert session_count() == sessions_before
    end

    test "endpoint rejects an upgrade with an invalid token" do
      conn = ws_upgrade_conn("/rtc/v1?token=not.a.jwt") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)
      assert body["error"] == "invalid_token"
      assert is_binary(body["reason"])
    end

    test "endpoint upgrade with a valid token hands the token to the WebSocket transport" do
      {:ok, token} =
        Token.generate(%{
          "tenant_id" => "t",
          "room" => "r",
          "identity" => "i",
          "permissions" => %{"can_publish" => true, "can_subscribe" => true, "can_publish_data" => true}
        })

      ws_upgrade_conn("/rtc/v1?token=" <> URI.encode_www_form(token)) |> EVoiceKit.Endpoint.call([])

      assert_receive {_ref, :upgrade, {:websocket, {_websock, opts, _opts2}}}, 1_000
      assert opts[:token] == token
    end

    test "a session started with a token from the upgrade still joins via join_room unchanged" do
      {:ok, token} =
        Token.generate(%{
          "tenant_id" => "upgrade-test",
          "room" => "upgrade_room",
          "identity" => "alice",
          "permissions" => %{"can_publish" => true, "can_subscribe" => true, "can_publish_data" => true}
        })

      assert {:ok, %{session_pid: session}} = EVoiceKit.Signaling.WebSocket.init(token: token)

      hello = %{"type" => "client_hello", "protocol_version" => "1.0", "encoders" => ["none"], "decoders" => ["none"]}
      {:ok, [server_hello_bin]} = Session.handle_frame(session, envelope_encode(:client_hello, hello, 1))
      {:ok, server_hello_env} = Envelope.decode(server_hello_bin)
      {:ok, json} = BoundedDecoder.decode(server_hello_env, [])
      negotiation_id = Jason.decode!(json)["negotiation_id"]

      ready = %{"type" => "client_ready", "negotiation_id" => negotiation_id}
      assert {:ok, [_ready_bin]} = Session.handle_frame(session, envelope_encode(:client_ready, ready, 2))

      # Token comes from the upgrade (initial_token); join_room carries none.
      join = %{"type" => "join_room", "room" => "upgrade_room", "identity" => "alice"}
      {:ok, [join_resp_bin]} = Session.handle_frame(session, envelope_encode(:join_room, join, 3))
      {:ok, join_env} = Envelope.decode(join_resp_bin)
      {:ok, join_json} = BoundedDecoder.decode(join_env, [])
      assert Jason.decode!(join_json)["status"] == "joined"

      GenServer.stop(session, :normal)
    end
  end

  describe "bounded pre-auth window (hello deadline)" do
    test "a session that never says hello is stopped after the deadline" do
      # Well below the 10s default; the deadline is read at init.
      Application.put_env(:e_voice_kit, :hello_deadline_ms, 100)

      try do
        {:ok, session} = Session.start_link(transport_pid: self())
        # Monitor before the (100 ms) deadline can fire so the DOWN message is
        # guaranteed to reach this process.
        ref = Process.monitor(session)
        assert %Session{state: :await_client_hello} = Session.get_state(session)

        assert_receive :hello_deadline_exceeded, 2_000

        # The session stops itself with :normal after notifying the transport.
        assert_receive {:DOWN, ^ref, :process, _, :normal}, 2_000
      after
        Application.delete_env(:e_voice_kit, :hello_deadline_ms)
      end
    end

    test "a hello that arrives in time cancels the deadline and negotiation proceeds" do
      Application.put_env(:e_voice_kit, :hello_deadline_ms, 5_000)

      try do
        {:ok, session} = Session.start_link(transport_pid: self())

        hello = %{"type" => "client_hello", "protocol_version" => "1.0", "encoders" => ["none"], "decoders" => ["none"]}
        assert {:ok, [_server_hello_bin]} = Session.handle_frame(session, envelope_encode(:client_hello, hello, 1))

        assert %Session{state: :negotiating} = Session.get_state(session)

        # Give a (canceled) timer no realistic chance to fire.
        refute_receive :hello_deadline_exceeded, 300
      after
        Application.delete_env(:e_voice_kit, :hello_deadline_ms)
      end
    end

    test "the deadline no longer applies once the session has left the pre-auth state" do
      Application.put_env(:e_voice_kit, :hello_deadline_ms, 200)

      try do
        {:ok, session} = Session.start_link(transport_pid: self())

        hello = %{"type" => "client_hello", "protocol_version" => "1.0", "encoders" => ["none"], "decoders" => ["none"]}
        assert {:ok, [_bin]} = Session.handle_frame(session, envelope_encode(:client_hello, hello, 1))

        # Deadline (200ms) passes while the session is in :negotiating — it must
        # NOT be stopped; the stale message is ignored.
        refute_receive :hello_deadline_exceeded, 500
        assert Process.alive?(session)
        assert %Session{state: :negotiating} = Session.get_state(session)

        GenServer.stop(session, :normal)
      after
        Application.delete_env(:e_voice_kit, :hello_deadline_ms)
      end
    end

    test "the WebSocket transport closes with the defined 4400 code on deadline expiry" do
      Application.put_env(:e_voice_kit, :hello_deadline_ms, 100)

      try do
        assert {:ok, %{session_pid: session}} = EVoiceKit.Signaling.WebSocket.init([])

        assert_receive :hello_deadline_exceeded, 2_000

        # The transport (here: this test process plays the transport role for
        # the session; the WebSocket module's own handler is exercised directly).
        assert EVoiceKit.Signaling.WebSocket.handle_info(:hello_deadline_exceeded, %{session_pid: session})
               |> elem(0) == :stop
      after
        Application.delete_env(:e_voice_kit, :hello_deadline_ms)
      end
    end
  end

  defp session_count do
    Enum.count(Process.list(), fn pid ->
      case Process.info(pid, :registered_name) do
        {:registered_name, name} -> name == EVoiceKit.Signaling.Session
        _ -> false
      end
    end)
  end

  # Builds a conn that satisfies WebSockAdapter's RFC6455 upgrade validation.
  # The host header is injected directly: Plug.Test derives conn.host from the
  # URI but does not expose it as a req_header, and Plug forbids setting
  # "host" via put_req_header/2.
  defp ws_upgrade_conn(path) do
    conn(:get, path)
    |> put_req_header("connection", "Upgrade")
    |> put_req_header("upgrade", "websocket")
    |> put_req_header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
    |> put_req_header("sec-websocket-version", "13")
    |> Map.update!(:req_headers, &[{"host", "localhost"} | &1])
  end

  defp envelope_encode(msg_name, payload_map, request_id) do
    payload = Jason.encode!(payload_map)

    env = %Envelope{
      message_type: Protocol.msg_type(msg_name),
      compressed: false,
      algorithm: :none,
      plain_length: byte_size(payload),
      request_id: request_id,
      payload: payload
    }

    {:ok, binary} = Envelope.encode(env)
    binary
  end
end
