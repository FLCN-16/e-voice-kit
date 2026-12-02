defmodule EVoiceKit.EndpointAuthTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias EVoiceKit.Auth.Token

  @issuer_key "test-only-issuer-key-with-at-least-32-bytes!"

  setup do
    original_issuer_key = System.get_env("EVK_TOKEN_ISSUER_KEY")
    # A valid issuer key must be configured so requests reach the call_id
    # validation branch (without it every request is 401 by design).
    System.put_env("EVK_TOKEN_ISSUER_KEY", @issuer_key)

    on_exit(fn ->
      case original_issuer_key do
        nil -> System.delete_env("EVK_TOKEN_ISSUER_KEY")
        key -> System.put_env("EVK_TOKEN_ISSUER_KEY", key)
      end
    end)

    :ok
  end

  describe "GET /rtc/v1 token-at-upgrade (D2)" do
    test "rejects the upgrade with 401 when no token is present" do
      conn = ws_upgrade_conn("/rtc/v1") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)
      assert body["error"] == "invalid_token"
      assert body["reason"] == "missing_auth_secret" or body["reason"] == "invalid_token_type"
    end

    test "rejects the upgrade with 401 on a tampered token" do
      {:ok, token} = Token.generate(%{"tenant_id" => "t", "room" => "r", "identity" => "i"})
      tampered = token <> "x"

      conn = ws_upgrade_conn("/rtc/v1?token=" <> URI.encode_www_form(tampered)) |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["error"] == "invalid_token"
    end

    test "rejects the upgrade with 401 on an expired token" do
      # Force expiry by crafting an already-expired token directly.
      expired = sign_expired_token()

      conn = ws_upgrade_conn("/rtc/v1?token=" <> URI.encode_www_form(expired)) |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["reason"] == "token_expired"
    end

    test "accepts the upgrade with a valid token and passes it to the session" do
      {:ok, token} =
        Token.generate(%{
          "tenant_id" => "t",
          "room" => "r",
          "identity" => "i",
          "permissions" => %{"can_publish" => true, "can_subscribe" => true, "can_publish_data" => true}
        })

      conn = ws_upgrade_conn("/rtc/v1?token=" <> URI.encode_www_form(token)) |> EVoiceKit.Endpoint.call([])

      # The Plug test adapter reports the upgrade back to the test process.
      assert_receive {ref, :upgrade, {:websocket, {websock, [token: tok], _opts}}}, 1_000
      assert is_reference(ref)
      assert websock == EVoiceKit.Signaling.WebSocket
      assert tok == token
      # 101 Switching Protocols — the upgrade was handed to the adapter.
      assert conn.status == 101
    end

    test "emits a webhook.rejected telemetry event on upgrade rejection" do
      test_pid = self()
      handler = "endpoint-auth-test-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(handler, [:webhook, :rejected], fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry_event, event, measurements, metadata})
        end, nil)

      on_exit(fn -> :telemetry.detach(handler) end)

      ws_upgrade_conn("/rtc/v1?token=garbage") |> EVoiceKit.Endpoint.call([])

      assert_receive {:telemetry_event, [:webhook, :rejected], %{count: 1}, metadata}, 1_000
      assert metadata.route == "/rtc/v1"
    end
  end

  describe "POST /calls/:call_id/reconfigure auth (D2)" do
    test "returns 401 without the issuer key" do
      System.delete_env("EVK_TOKEN_ISSUER_KEY")

      conn =
        conn(:post, "/calls/01234567-89ab-cdef/reconfigure", %{"stt_provider" => "deepgram"})
        |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["error"] == "issuer_unauthorized"
    end

    test "returns 401 with a wrong issuer key" do
      conn =
        conn(:post, "/calls/01234567-89ab-cdef/reconfigure", %{"stt_provider" => "deepgram"})
        |> put_req_header("x-evk-issuer-key", "wrong-key-wrong-key-wrong-key-wrong")
        |> EVoiceKit.Endpoint.call([])

      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["error"] == "issuer_unauthorized"
    end

    test "returns 400 (not a crash) with a valid key but a malformed call_id" do
      conn =
        conn(:post, "/calls/not%20a%20uuid!/reconfigure", %{})
        |> put_req_header("x-evk-issuer-key", @issuer_key)
        |> EVoiceKit.Endpoint.call([])

      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"] == "invalid_call_id"
    end

    test "returns 404 with a valid key and well-formed call_id for an unknown call" do
      conn =
        conn(:post, "/calls/01234567-89ab-cdef-0000-000000000000/reconfigure", %{})
        |> put_req_header("x-evk-issuer-key", @issuer_key)
        |> EVoiceKit.Endpoint.call([])

      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "call_not_found"
    end

    test "atom count is unchanged after 1000 distinct malicious call_id values" do
      # Warm up first-request code paths (logger, telemetry, MIME lookups) so
      # the assertion isolates per-input atom creation: the String.to_atom bug
      # this test pins would add ~1000 atoms below; a bounded warm-up adds none.
      for i <- 1..50 do
        conn =
          conn(:post, "/calls/warmup_#{i}_malicious!/reconfigure", %{})
          |> put_req_header("x-evk-issuer-key", @issuer_key)
          |> EVoiceKit.Endpoint.call([])

        assert conn.status == 400
      end

      atoms_before = :erlang.system_info(:atom_count)

      for i <- 1..1000 do
        malicious = "evil_call_id_#{i}_with_underscores_and_symbols!"

        conn =
          conn(:post, "/calls/#{URI.encode_www_form(malicious)}/reconfigure", %{})
          |> put_req_header("x-evk-issuer-key", @issuer_key)
          |> EVoiceKit.Endpoint.call([])

        assert conn.status == 400
      end

      atoms_after = :erlang.system_info(:atom_count)

      assert atoms_after <= atoms_before + 10,
             "atom table grew from #{atoms_before} to #{atoms_after} — atoms are being created from request input"
    end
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

  # Crafts a token signed with the test secret whose exp is in the past.
  defp sign_expired_token do
    secret = System.get_env("EVK_AUTH_SECRET")
    now = System.system_time(:second)

    claims = %{
      "tenant_id" => "t",
      "room" => "r",
      "identity" => "i",
      "exp" => now - 100,
      "iat" => now - 200
    }

    header = %{"alg" => "HS256", "typ" => "JWT"}
    {:ok, header_json} = Jason.encode(header)
    {:ok, payload_json} = Jason.encode(claims)

    b64 = fn bin -> Base.url_encode64(bin, padding: false) end
    signing_input = b64.(header_json) <> "." <> b64.(payload_json)
    sig = :crypto.mac(:hmac, :sha256, secret, signing_input)

    signing_input <> "." <> b64.(sig)
  end
end
