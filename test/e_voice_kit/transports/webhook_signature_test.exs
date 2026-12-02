defmodule EVoiceKit.Transports.WebhookSignatureTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias EVoiceKit.Endpoint

  @fixtures "../../fixtures/webhook_signature.json"
            |> Path.expand(__DIR__)
            |> File.read!()
            |> Jason.decode!()

  @keys [
    :twilio_auth_token,
    :twilio_webhook_base_url,
    :telnyx_public_key,
    :telnyx_webhook_tolerance,
    :vonage_api_signature_secret
  ]

  # Pinned Telnyx vectors carry a fixed 2025 signing timestamp, so the valid-vector
  # tests run with the window wide open. The replay test sets a tight window and
  # asserts the same vector is then rejected as stale.
  @wide_tolerance 4_102_444_800

  setup do
    Enum.each(@keys, &Application.delete_env(:e_voice_kit, &1))

    Application.put_env(:e_voice_kit, :twilio_auth_token, @fixtures["twilio"]["secret"])
    Application.put_env(:e_voice_kit, :twilio_webhook_base_url, @fixtures["twilio"]["base_url"])
    Application.put_env(:e_voice_kit, :telnyx_public_key, @fixtures["telnyx"]["public_key"])
    Application.put_env(:e_voice_kit, :telnyx_webhook_tolerance, @wide_tolerance)
    Application.put_env(:e_voice_kit, :vonage_api_signature_secret, @fixtures["vonage"]["secret"])

    on_exit(fn -> Enum.each(@keys, &Application.delete_env(:e_voice_kit, &1)) end)

    attach_rejections()
    :ok
  end

  # Twilio — captured valid vectors return 200; missing/invalid return 403
  # before any route code runs.

  test "captured valid Twilio status vector returns 200 with no rejection event" do
    conn =
      post_webhook(
        @fixtures["twilio"]["status"],
        @fixtures["twilio"]["status"]["valid_signature"]
      )

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["received"] == true
    refute_received {:webhook_rejected, _}
  end

  test "captured valid Twilio recording vector returns 200" do
    conn =
      post_webhook(
        @fixtures["twilio"]["recording"],
        @fixtures["twilio"]["recording"]["valid_signature"]
      )

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["received"] == true
    refute_received {:webhook_rejected, _}
  end

  test "Twilio route rejects a missing signature with 403 and webhook.rejected" do
    conn = post_webhook(@fixtures["twilio"]["status"], nil)

    assert_invalid_signature(conn, "/webhooks/twilio/status", :twilio, :missing_signature)
  end

  test "Twilio route rejects a captured invalid signature with 403 and webhook.rejected" do
    conn =
      post_webhook(
        @fixtures["twilio"]["status"],
        @fixtures["twilio"]["status"]["invalid_signature"]
      )

    assert_invalid_signature(conn, "/webhooks/twilio/status", :twilio, :invalid_signature)
  end

  test "Twilio signature is bound to the URL: a status signature on the recording route fails" do
    status = @fixtures["twilio"]["status"]

    conn =
      post_webhook(%{status | "path" => "/webhooks/twilio/recording"}, status["valid_signature"])

    assert_invalid_signature(conn, "/webhooks/twilio/recording", :twilio, :invalid_signature)
  end

  # Telnyx — Ed25519 over "{timestamp}|{raw body}", verified against a vector
  # produced independently with OpenSSL.

  test "captured valid Telnyx vector (OpenSSL-signed) returns 200 with no rejection event" do
    conn = telnyx_webhook(@fixtures["telnyx"], @fixtures["telnyx"]["valid_signature"])

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["received"] == true
    refute_received {:webhook_rejected, _}
  end

  test "Telnyx route rejects a missing signature with 403 and webhook.rejected" do
    conn = telnyx_webhook(@fixtures["telnyx"], nil)

    assert_invalid_signature(conn, "/webhooks/telnyx/events", :telnyx, :missing_signature)
  end

  test "Telnyx route rejects a valid signature over a different payload (tampered body) with 403" do
    conn =
      telnyx_webhook(@fixtures["telnyx"], @fixtures["telnyx"]["signature_over_other_payload"])

    assert_invalid_signature(conn, "/webhooks/telnyx/events", :telnyx, :invalid_signature)
  end

  test "Telnyx route rejects a stale timestamp outside the replay window" do
    Application.put_env(:e_voice_kit, :telnyx_webhook_tolerance, 300)

    conn = telnyx_webhook(@fixtures["telnyx"], @fixtures["telnyx"]["valid_signature"])

    assert_invalid_signature(conn, "/webhooks/telnyx/events", :telnyx, :stale_timestamp)
  end

  test "Telnyx route rejects a malformed timestamp with 403" do
    conn =
      telnyx_webhook(
        %{@fixtures["telnyx"] | "timestamp" => "not-a-number"},
        @fixtures["telnyx"]["valid_signature"]
      )

    assert_invalid_signature(conn, "/webhooks/telnyx/events", :telnyx, :invalid_timestamp)
  end

  # Vonage — HS256 bearer JWT per the signed-webhooks docs.

  test "captured valid Vonage vector returns 200 with no rejection event" do
    conn = vonage_webhook(@fixtures["vonage"], valid_vonage_jwt())

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["received"] == true
    refute_received {:webhook_rejected, _}
  end

  test "Vonage route rejects a missing bearer token with 403 and webhook.rejected" do
    conn = vonage_webhook(@fixtures["vonage"], nil)

    assert_invalid_signature(conn, "/webhooks/vonage/events", :vonage, :missing_signature)
  end

  test "Vonage route rejects a JWT signed with the wrong secret with 403" do
    conn = vonage_webhook(@fixtures["vonage"], wrong_secret_vonage_jwt())

    assert_invalid_signature(conn, "/webhooks/vonage/events", :vonage, :invalid_signature)
  end

  test "Vonage route rejects an expired JWT with 403" do
    conn = vonage_webhook(@fixtures["vonage"], expired_vonage_jwt())

    assert_invalid_signature(conn, "/webhooks/vonage/events", :vonage, :token_expired)
  end

  test "Vonage route rejects a tampered body when payload_hash is pinned in the JWT" do
    tampered =
      Map.merge(@fixtures["vonage"], %{
        "body" => "{\"uuid\":\"tampered-not-the-signed-call\",\"status\":\"completed\"}"
      })

    conn = vonage_webhook(tampered, valid_vonage_jwt())

    assert_invalid_signature(conn, "/webhooks/vonage/events", :vonage, :payload_hash_mismatch)
  end

  # Fail-closed behavior and non-webhook surface.

  test "each carrier route fails closed with 403 :not_configured while its secret is unset" do
    Application.delete_env(:e_voice_kit, :twilio_auth_token)
    Application.delete_env(:e_voice_kit, :telnyx_public_key)
    Application.delete_env(:e_voice_kit, :vonage_api_signature_secret)

    conn =
      post_webhook(
        @fixtures["twilio"]["status"],
        @fixtures["twilio"]["status"]["valid_signature"]
      )

    assert_invalid_signature(conn, "/webhooks/twilio/status", :twilio, :not_configured)

    conn = telnyx_webhook(@fixtures["telnyx"], @fixtures["telnyx"]["valid_signature"])
    assert_invalid_signature(conn, "/webhooks/telnyx/events", :telnyx, :not_configured)

    conn = vonage_webhook(@fixtures["vonage"], valid_vonage_jwt())
    assert_invalid_signature(conn, "/webhooks/vonage/events", :vonage, :not_configured)
  end

  test "non-webhook routes are not gated by signature verification" do
    conn = conn(:get, "/health") |> Endpoint.call([])

    assert conn.status == 200
  end

  # Helpers

  # Vonage JWTs are built at test time from the pinned claims and secret so no
  # token literals are committed — secret scanners flag even synthetic JWTs.
  defp valid_vonage_jwt,
    do: build_vonage_jwt(@fixtures["vonage"]["claims"], @fixtures["vonage"]["secret"])

  defp expired_vonage_jwt,
    do: build_vonage_jwt(@fixtures["vonage"]["expired_claims"], @fixtures["vonage"]["secret"])

  defp wrong_secret_vonage_jwt,
    do: build_vonage_jwt(@fixtures["vonage"]["claims"], "not-the-pinned-secret")

  defp build_vonage_jwt(claims, secret) do
    header = Base.url_encode64(Jason.encode!(%{"alg" => "HS256", "typ" => "JWT"}), padding: false)
    payload = Base.url_encode64(Jason.encode!(claims), padding: false)

    signature =
      :crypto.mac(:hmac, :sha256, secret, header <> "." <> payload)
      |> Base.url_encode64(padding: false)

    header <> "." <> payload <> "." <> signature
  end

  defp post_webhook(spec, signature) do
    conn(:post, spec["path"], spec["body"])
    |> put_req_header("content-type", spec["content_type"])
    |> maybe_put("x-twilio-signature", signature)
    |> Endpoint.call([])
  end

  defp telnyx_webhook(spec, signature) do
    conn(:post, spec["path"], spec["body"])
    |> put_req_header("content-type", spec["content_type"])
    |> put_req_header("telnyx-timestamp", spec["timestamp"])
    |> maybe_put("telnyx-signature-ed25519", signature)
    |> Endpoint.call([])
  end

  defp vonage_webhook(spec, jwt) do
    conn(:post, spec["path"], spec["payload"] || spec["body"])
    |> put_req_header("content-type", spec["content_type"])
    |> maybe_put("authorization", if(jwt, do: "Bearer " <> jwt, else: nil))
    |> Endpoint.call([])
  end

  defp maybe_put(conn, _header, nil), do: conn
  defp maybe_put(conn, header, value), do: put_req_header(conn, header, value)

  defp attach_rejections do
    handler_id = "webhook-signature-test-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler_id,
      [:webhook, :rejected],
      fn _event, _measurements, metadata, _ ->
        send(parent, {:webhook_rejected, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp assert_invalid_signature(conn, route, provider, reason) do
    assert conn.status == 403

    body = Jason.decode!(conn.resp_body)
    assert body["error"] == "invalid_signature"
    assert body["reason"] == to_string(reason)

    # The 403 is emitted at the trust boundary: no route-handler response ever
    # ran (route handlers answer 200 with different shapes).
    assert_received {:webhook_rejected, metadata}
    assert metadata[:route] == route
    assert metadata[:provider] == provider
    assert metadata[:reason] == reason
  end
end
