defmodule EVoiceKit.Webhooks.VerifyTelnyx do
  @moduledoc """
  Telnyx webhook signature verification (production-hardening D3).

  Scheme (Telnyx docs, "Webhook fundamentals" —
  <https://developers.telnyx.com/docs/development/api-fundamentals/webhooks/receiving-webhooks>,
  retrieved 2026-12-02): Telnyx sends an Ed25519 signature in
  `telnyx-signature-ed25519` (Base64-encoded) plus `telnyx-timestamp` (Unix
  seconds of signing). The signature is computed over the string
  `"{timestamp}|{raw json payload}"` with the account public key from the
  Mission Control Portal. Verification must use the exact raw body bytes — the
  payload is never re-serialized before checking.

  A replay window (Telnyx guidance: reject timestamps outside the
  application's replay window) defaults to 300 s and is configurable via
  `:telnyx_webhook_tolerance` (env `TELNYX_WEBHOOK_TOLERANCE`).

  Key: `:telnyx_public_key` (env `TELNYX_PUBLIC_KEY`), Base64 of the raw
  32-byte public key. Verification is fail-closed: an unconfigured key
  rejects the request.
  """

  @behaviour EVoiceKit.Webhooks.Verifier

  @signature_header "telnyx-signature-ed25519"
  @timestamp_header "telnyx-timestamp"

  @impl true
  def provider, do: :telnyx

  @impl true
  def verify(conn, raw_body) do
    case public_key() do
      nil ->
        {:error, :not_configured}

      key ->
        with {:ok, signature_b64} <- fetch_header(conn, @signature_header),
             {:ok, timestamp} <- fetch_header(conn, @timestamp_header),
             {:ok, signature} <- decode_signature(signature_b64),
             :ok <- within_window?(timestamp),
             true <- valid_signature?(timestamp, raw_body, signature, key) do
          :ok
        else
          :error -> {:error, :missing_signature}
          {:error, reason} -> {:error, reason}
          false -> {:error, :invalid_signature}
        end
    end
  end

  defp decode_signature(b64) do
    case Base.decode64(b64) do
      {:ok, signature} -> {:ok, signature}
      :error -> {:error, :invalid_signature}
    end
  end

  defp valid_signature?(timestamp, raw_body, signature, key) do
    signed_payload = timestamp <> "|" <> raw_body
    :crypto.verify(:eddsa, :none, signed_payload, signature, [key, :ed25519])
  end

  defp within_window?(timestamp) do
    case Integer.parse(timestamp) do
      {seconds, ""} ->
        tolerance = Application.get_env(:e_voice_kit, :telnyx_webhook_tolerance, 300)

        if abs(System.os_time(:second) - seconds) <= tolerance,
          do: :ok,
          else: {:error, :stale_timestamp}

      _ ->
        {:error, :invalid_timestamp}
    end
  end

  defp fetch_header(conn, header) do
    case Plug.Conn.get_req_header(conn, header) do
      [value | _] -> {:ok, value}
      [] -> :error
    end
  end

  defp public_key do
    case Application.get_env(:e_voice_kit, :telnyx_public_key) do
      key when is_binary(key) and key != "" -> Base.decode64!(key)
      _ -> nil
    end
  end
end
