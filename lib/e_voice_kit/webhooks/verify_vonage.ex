defmodule EVoiceKit.Webhooks.VerifyVonage do
  @moduledoc """
  Vonage webhook signature verification (production-hardening D3).

  Scheme (Vonage docs: "How do I verify that the Voice API Webhook request and
  its payload has not been tampered with during transit" —
  <https://api.support.vonage.com/hc/en-us/articles/19033783342876>, and the
  Voice API Webhook Reference —
  <https://developer.vonage.com/en/voice/voice-api/webhook-reference>,
  retrieved 2026-12-02): signed webhooks carry an HS256 JWT in the
  `Authorization: Bearer` header, signed with the application's signature
  secret. The `api_key` claim identifies which signature secret signed the
  request (this deployment holds one secret). The `exp` claim is validated;
  when a `payload_hash` claim is present it must equal the SHA-256 hex digest
  of the raw request body.

  Secret: `:vonage_api_signature_secret` (env `VONAGE_API_SIGNATURE_SECRET`).
  Verification is fail-closed: an unconfigured secret rejects the request.
  """

  @behaviour EVoiceKit.Webhooks.Verifier

  @impl true
  def provider, do: :vonage

  @impl true
  def verify(conn, raw_body) do
    case secret() do
      nil ->
        {:error, :not_configured}

      secret ->
        case signed_payload(conn) do
          {:ok, payload} ->
            case valid?(payload, secret, raw_body) do
              :ok -> :ok
              {:error, reason} -> {:error, reason}
            end

          :error ->
            {:error, :missing_signature}
        end
    end
  end

  defp signed_payload(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      [value | _] ->
        case String.split(value, "Bearer ", parts: 2, case: :insensitive) do
          [_, jwt] -> {:ok, String.trim(jwt)}
          _ -> :error
        end

      [] ->
        :error
    end
  end

  defp valid?(jwt, secret, raw_body) do
    with [header_b64, payload_b64, signature_b64] <- String.split(jwt, ".", parts: 3),
         {:ok, %{"alg" => "HS256"}} <- decode_json(header_b64),
         {:ok, signature} <- url_decode64(signature_b64),
         expected = :crypto.mac(:hmac, :sha256, secret, header_b64 <> "." <> payload_b64),
         true <- Plug.Crypto.secure_compare(expected, signature),
         {:ok, claims} <- decode_json(payload_b64),
         :ok <- unexpired?(claims),
         :ok <- payload_hash_ok?(claims, raw_body) do
      :ok
    else
      {:error, :token_expired} -> {:error, :token_expired}
      {:error, :payload_hash_mismatch} -> {:error, :payload_hash_mismatch}
      false -> {:error, :invalid_signature}
      _ -> {:error, :malformed_token}
    end
  end

  defp unexpired?(claims) do
    now = System.os_time(:second)

    case claims do
      %{"exp" => exp} when is_integer(exp) and exp >= now -> :ok
      %{"exp" => _} -> {:error, :token_expired}
      _ -> {:error, :malformed_token}
    end
  end

  # payload_hash is optional per Vonage's docs; when present it binds the JWT to
  # this exact body. The JWT signature already covers the claim, so a caller
  # cannot strip it without failing the signature check.
  defp payload_hash_ok?(claims, raw_body) do
    case claims do
      %{"payload_hash" => hash} when is_binary(hash) ->
        expected = Base.encode16(:crypto.hash(:sha256, raw_body), case: :lower)

        if Plug.Crypto.secure_compare(expected, hash),
          do: :ok,
          else: {:error, :payload_hash_mismatch}

      _ ->
        :ok
    end
  end

  defp decode_json(segment) do
    with {:ok, bytes} <- Base.url_decode64(segment, padding: false),
         {:ok, json} <- Jason.decode(bytes) do
      {:ok, json}
    else
      _ -> :error
    end
  end

  defp url_decode64(segment) do
    case Base.url_decode64(segment, padding: false) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> :error
    end
  end

  defp secret, do: Application.get_env(:e_voice_kit, :vonage_api_signature_secret)
end
