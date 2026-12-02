defmodule EVoiceKit.Webhooks.Verification do
  @moduledoc """
  Trust-boundary plug for the inbound carrier webhook routes (D3).

  Routes a `/webhooks/*` conn to the provider's verification plug and rejects
  missing or invalid signatures with 403 before any route/session code runs.
  Every rejection emits `[:webhook, :rejected]` (the D7 telemetry contract).

  Verification is fail-closed: when a provider secret is not configured, the
  route rejects with reason `:not_configured` rather than accepting traffic.

  Non-webhook paths pass through untouched.
  """

  alias EVoiceKit.Telemetry
  alias EVoiceKit.Webhooks.{VerifyTelnyx, VerifyTwilio, VerifyVonage}

  import Plug.Conn

  @routes %{
    "/webhooks/twilio/status" => VerifyTwilio,
    "/webhooks/twilio/recording" => VerifyTwilio,
    "/webhooks/telnyx/events" => VerifyTelnyx,
    "/webhooks/vonage/events" => VerifyVonage
  }

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    case Map.fetch(@routes, conn.request_path) do
      {:ok, verifier} -> verify_or_reject(conn, verifier)
      :error -> conn
    end
  end

  @doc "Reassembles the raw request body cached by `EVoiceKit.WebhookBodyReader`."
  def raw_body(conn) do
    (conn.assigns[:raw_body] || [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp verify_or_reject(conn, verifier) do
    case verifier.verify(conn, raw_body(conn)) do
      :ok ->
        conn

      {:error, reason} ->
        Telemetry.webhook_rejected(%{
          route: conn.request_path,
          provider: verifier.provider(),
          reason: reason
        })

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          403,
          Jason.encode!(%{"error" => "invalid_signature", "reason" => to_string(reason)})
        )
        |> halt()
    end
  end
end
