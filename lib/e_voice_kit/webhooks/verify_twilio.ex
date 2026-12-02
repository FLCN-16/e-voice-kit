defmodule EVoiceKit.Webhooks.VerifyTwilio do
  @moduledoc """
  Twilio webhook signature verification (production-hardening D3).

  Scheme (Twilio docs, "Secure webhooks" —
  <https://www.twilio.com/docs/usage/webhooks/webhooks-security>, retrieved
  2026-12-02): Twilio sends the signature in the `X-Twilio-Signature` header as
  `Base64(HMAC-SHA1(auth_token, message))` where `message` is the exact full
  URL Twilio requested (scheme, host, port, path, query string) followed by the
  `name` + `value` of every POST parameter, sorted alphabetically by name and
  concatenated with no delimiters.

  Only `application/x-www-form-urlencoded` callbacks are covered — Twilio's
  status and recording callbacks use that encoding. Behind a TLS-terminating
  proxy the reconstructed URL may differ from the one Twilio signed; pin the
  externally visible origin with `:twilio_webhook_base_url` (env
  `TWILIO_WEBHOOK_BASE_URL`, e.g. `"https://voice.example.com"`). When unset,
  the URL is rebuilt from the connection, honouring `X-Forwarded-Proto` /
  `X-Forwarded-Host` when present.

  Secret: `:twilio_auth_token` (env `TWILIO_AUTH_TOKEN`). Verification is
  fail-closed: an unconfigured secret rejects the request.
  """

  @behaviour EVoiceKit.Webhooks.Verifier

  @header "x-twilio-signature"

  @impl true
  def provider, do: :twilio

  @impl true
  def verify(conn, _raw_body) do
    case secret() do
      nil ->
        {:error, :not_configured}

      token ->
        case fetch_signature(conn) do
          {:ok, provided} ->
            if valid?(conn, token, provided), do: :ok, else: {:error, :invalid_signature}

          :error ->
            {:error, :missing_signature}
        end
    end
  end

  defp valid?(conn, token, provided) do
    message = request_url(conn) <> signed_params(conn.body_params)
    expected = Base.encode64(:crypto.mac(:hmac, :sha, token, message))
    Plug.Crypto.secure_compare(expected, provided)
  end

  defp signed_params(params) do
    params
    |> Enum.map(fn {name, value} -> {to_string(name), param_value(value)} end)
    |> Enum.sort()
    |> Enum.map(fn {name, value} -> name <> value end)
    |> IO.iodata_to_binary()
  end

  defp param_value(value) when is_binary(value), do: value
  defp param_value(value), do: to_string(value)

  defp request_url(conn) do
    case Application.get_env(:e_voice_kit, :twilio_webhook_base_url) do
      base when is_binary(base) and base != "" ->
        base <> conn.request_path <> query_part(conn)

      _ ->
        scheme = forwarded(conn, "x-forwarded-proto") || to_string(conn.scheme)
        host = forwarded(conn, "x-forwarded-host") || conn.host

        scheme <>
          "://" <> host <> port_part(conn, scheme) <> conn.request_path <> query_part(conn)
    end
  end

  defp query_part(conn) do
    if conn.query_string == "", do: "", else: "?" <> conn.query_string
  end

  defp port_part(conn, "https") when conn.port == 443, do: ""
  defp port_part(conn, "http") when conn.port == 80, do: ""
  defp port_part(conn, _scheme), do: ":#{conn.port}"

  defp forwarded(conn, header) do
    case Plug.Conn.get_req_header(conn, header) do
      [value | _] -> value
      [] -> nil
    end
  end

  defp fetch_signature(conn) do
    case Plug.Conn.get_req_header(conn, @header) do
      [signature | _] -> {:ok, signature}
      [] -> :error
    end
  end

  defp secret, do: Application.get_env(:e_voice_kit, :twilio_auth_token)
end
