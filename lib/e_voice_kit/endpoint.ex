
defmodule EVoiceKit.Endpoint do
  @moduledoc """
  HTTP and WebSocket router for incoming carrier webhooks and media streams.

  Powered by Plug and Bandit.
  """

  use Plug.Router
  require Logger

  plug(CORSPlug, origin: ["*"])
  plug(:match)

  # Support both JSON and URL-encoded form data (required for Twilio webhooks).
  # The body_reader caches the raw bytes so webhook signature verification (D3)
  # hashes exactly what the carrier sent, not the re-encoded parse.
  plug(Plug.Parsers,
    parsers: [:urlencoded, :json],
    pass: ["*/*"],
    json_decoder: Jason,
    body_reader: {EVoiceKit.WebhookBodyReader, :read, []}
  )

  plug(EVoiceKit.Webhooks.Verification)
  plug(:dispatch)

  # Health Check Endpoint (liveness only — never reports down from config drift)
  get "/health" do
    active_calls = EVoiceKit.active_calls_count()

    response = %{
      "status" => "healthy",
      "active_calls" => active_calls,
      "timestamp" => System.system_time(:second)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(response))
  end

  # Readiness Probe — gates a node out of load-balancer rotation when it cannot
  # serve traffic (dev-default secret, dead registry, unconfigured providers).
  get "/ready" do
    {ready?, checks} = EVoiceKit.Health.ready()

    status = if ready?, do: 200, else: 503
    body = %{"status" => if(ready?, do: "ready", else: "not_ready"), "checks" => checks}

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  # Inbound Twilio Media Stream WebSocket
  # Timeout set to :infinity so telephony calls are not dropped during holds or long silences
  get "/media/twilio" do
    conn
    |> WebSockAdapter.upgrade(EVoiceKit.Transports.TwilioWebSocket, [], timeout: :infinity)
    |> halt()
  end

  # Inbound Telnyx Media Stream WebSocket
  get "/media/telnyx" do
    conn
    |> WebSockAdapter.upgrade(EVoiceKit.Transports.TelnyxWebSocket, [], timeout: :infinity)
    |> halt()
  end

  # Inbound Vonage Media Stream WebSocket
  get "/media/vonage" do
    conn
    |> WebSockAdapter.upgrade(EVoiceKit.Transports.VonageWebSocket, [], timeout: :infinity)
    |> halt()
  end

  # Webhook to return TwiML for Twilio inbound phone calls
  post "/twiml" do
    host = conn.host
    proto = if conn.scheme == :https, do: "wss", else: "ws"
    stream_url = "#{proto}://#{host}:#{conn.port}/media/twilio"

    to_number = conn.params["To"] || ""
    from_number = conn.params["From"] || ""
    tenant_id = conn.params["tenant_id"] || ""
    assistant_id = conn.params["assistant_id"] || ""

    stream_params =
      [
        {"caller_number", from_number},
        {"dialed_number", to_number},
        {"tenant_id", tenant_id},
        {"assistant_id", assistant_id}
      ]
      |> Enum.reject(fn {_k, v} -> v == "" end)
      |> Enum.map(fn {k, v} -> ~s(      <Parameter name="#{k}" value="#{v}" />\n) end)
      |> Enum.join()

    twiml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Response>
      <Connect>
        <Stream url="#{stream_url}">
    #{stream_params}    </Stream>
      </Connect>
    </Response>
    """

    conn
    |> put_resp_content_type("application/xml")
    |> send_resp(200, twiml)
  end

  # Dynamic Call Reconfiguration Endpoint.
  #
  # D2: this endpoint hot-swaps providers and injects prompts on a live call,
  # so it is guarded by the same issuer key as token issuance, and call_id is
  # validated against a bounded UUID-charset format before use.
  post "/calls/:call_id/reconfigure" do
    cond do
      not authorized_issuer?(conn) ->
        EVoiceKit.Telemetry.webhook_rejected(%{route: "/calls/:call_id/reconfigure", reason: :issuer_unauthorized})

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{"error" => "issuer_unauthorized"}))

      not valid_call_id?(call_id) ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(400, Jason.encode!(%{"error" => "invalid_call_id"}))

      true ->
        case EVoiceKit.reconfigure_call(call_id, conn.body_params) do
          :ok ->
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(200, Jason.encode!(%{"status" => "reconfigured", "call_id" => call_id}))

          {:error, :not_found} ->
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(404, Jason.encode!(%{"error" => "call_not_found"}))

          {:error, reason} ->
            conn
            |> put_resp_content_type("application/json")
            |> send_resp(400, Jason.encode!(%{"error" => to_string(reason)}))
        end
    end
  end

  # Twilio Call Status Callback Webhook
  post "/webhooks/twilio/status" do
    call_sid = conn.params["CallSid"] || ""
    call_status = conn.params["CallStatus"] || ""
    duration = conn.params["CallDuration"] || conn.params["Duration"]

    Logger.info("[Twilio:Webhook] Call #{call_sid} status: #{call_status}, duration: #{duration}s")
    canonical_status = EVoiceKit.Providers.Events.normalize_webhook_status(conn.params)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{"received" => true, "status" => to_string(canonical_status)}))
  end

  # Twilio Call Recording Callback Webhook
  post "/webhooks/twilio/recording" do
    call_sid = conn.params["CallSid"] || ""
    recording_url = conn.params["RecordingUrl"] || ""
    duration = conn.params["RecordingDuration"] || ""

    Logger.info("[Twilio:Webhook] Call #{call_sid} recording ready: #{recording_url} (#{duration}s)")

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{"received" => true, "recording_url" => recording_url}))
  end

  # Telnyx Call Control Webhook
  post "/webhooks/telnyx/events" do
    data = conn.body_params["data"] || conn.params
    event_type = get_in(data, ["event_type"]) || conn.params["event_type"]
    call_id = get_in(data, ["payload", "call_control_id"]) || conn.params["call_control_id"]

    Logger.info("[Telnyx:Webhook] Event: #{event_type}, CallControlId: #{call_id}")
    canonical_status = EVoiceKit.Providers.Events.normalize_webhook_status(%{"event_type" => event_type})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{"received" => true, "canonical_event" => to_string(canonical_status)}))
  end

  # Vonage Voice Webhook
  post "/webhooks/vonage/events" do
    uuid = conn.params["uuid"] || ""
    status = conn.params["status"] || ""

    Logger.info("[Vonage:Webhook] Call #{uuid} status: #{status}")
    canonical_status = EVoiceKit.Providers.Events.normalize_webhook_status(conn.params)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{"received" => true, "status" => to_string(canonical_status)}))
  end

  # Fallback 404
  # Native WebRTC SFU Signaling WebSocket Endpoint.
  #
  # D2: the token is verified BEFORE the socket is accepted — an invalid,
  # expired or missing token is rejected at upgrade with HTTP 401 and a
  # machine-readable error code, so no session process is ever spawned for an
  # unauthenticated connection. The verified token still flows into
  # Signaling.Session so `join_room` keeps working unchanged.
  #
  # BREAKING (deployment-coordinated): clients must pass the token in the
  # query string (`?token=...` or `?access_token=...`).
  get "/rtc/v1" do
    conn = fetch_query_params(conn)
    token = conn.query_params["token"] || conn.query_params["access_token"]

    case EVoiceKit.Auth.Token.verify(token) do
      {:ok, _claims} ->
        conn
        |> WebSockAdapter.upgrade(EVoiceKit.Signaling.WebSocket, [token: token], timeout: :infinity)
        |> halt()

      {:error, reason} ->
        EVoiceKit.Telemetry.webhook_rejected(%{route: "/rtc/v1", reason: reason})

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{"error" => "invalid_token", "reason" => token_error_reason(reason)}))
        |> halt()
    end
  end

  # Public, rate-limited credential for the fixed browser demo room. Nginx exposes
  # this endpoint with a per-IP rate limit; the application port is loopback-only.
  post "/rtc/v1/demo-token" do
    room = "browser-example"
    identity = "web-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    ttl = 300

    claims = %{
      "tenant_id" => "public-demo",
      "room" => room,
      "identity" => identity,
      "permissions" => %{
        "can_publish" => true,
        "can_subscribe" => true,
        "can_publish_data" => false
      }
    }

    case EVoiceKit.Auth.Token.generate(claims, ttl: ttl) do
      {:ok, token} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(%{
          "token" => token,
          "tenant_id" => "public-demo",
          "room" => room,
          "identity" => identity,
          "expires_in" => ttl
        }))

      {:error, reason} ->
        Logger.error("Unable to issue browser demo token: #{inspect(reason)}")

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(503, Jason.encode!(%{"error" => "demo_token_unavailable"}))
    end
  end

  # Token issuance for tenant applications is a backend-only operation. The issuer key must never be shipped
  # to browser/mobile clients; end users receive short-lived tokens from their backend.
  post "/rtc/v1/token" do
    authorized = authorized_issuer?(conn)

    params = conn.body_params
    tenant_id = params["tenant_id"]
    room = params["room"]
    identity = params["identity"]
    permissions = params["permissions"]
    ttl = params["ttl"] || 3600

    valid_request =
      Enum.all?([tenant_id, room, identity], &(is_binary(&1) and byte_size(&1) in 1..256)) and
        is_map(permissions) and
        Enum.all?(["can_publish", "can_subscribe", "can_publish_data"], fn key ->
          is_boolean(Map.get(permissions, key))
        end) and is_integer(ttl) and ttl in 1..3600

    cond do
      not authorized ->
        EVoiceKit.Telemetry.webhook_rejected(%{
          route: "/rtc/v1/token",
          reason: :issuer_unauthorized
        })

        conn |> put_resp_content_type("application/json") |> send_resp(401, Jason.encode!(%{"error" => "issuer_unauthorized"}))

      not valid_request ->
        conn |> put_resp_content_type("application/json") |> send_resp(400, Jason.encode!(%{"error" => "invalid_token_request"}))

      true ->
        claims = %{
          "tenant_id" => tenant_id,
          "room" => room,
          "identity" => identity,
          "permissions" => permissions
        }

        case EVoiceKit.Auth.Token.generate(claims, ttl: ttl) do
          {:ok, token} ->
            response = %{
              "token" => token,
              "tenant_id" => tenant_id,
              "room" => room,
              "identity" => identity,
              "permissions" => permissions,
              "ws_url" => "/rtc/v1?token=" <> URI.encode_www_form(token),
              "expires_in" => ttl
            }

            conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(response))

          {:error, reason} ->
            Logger.error("Token issuance failed: #{inspect(reason)}")
            conn |> put_resp_content_type("application/json") |> send_resp(503, Jason.encode!(%{"error" => "token_issuer_unavailable"}))
        end
    end
  end

  # Fallback 404
  match _ do
    send_resp(conn, 404, "Not Found")
  end

  # --- D2 trust-boundary helpers ---

  # Same guard as token issuance: the caller must present the configured
  # EVK_TOKEN_ISSUER_KEY (>= 32 bytes) in the x-evk-issuer-key header,
  # compared in constant time.
  defp authorized_issuer?(conn) do
    configured_issuer_key = System.get_env("EVK_TOKEN_ISSUER_KEY")
    provided_issuer_key = Plug.Conn.get_req_header(conn, "x-evk-issuer-key") |> List.first()

    is_binary(configured_issuer_key) and byte_size(configured_issuer_key) >= 32 and
      is_binary(provided_issuer_key) and
      Plug.Crypto.secure_compare(configured_issuer_key, provided_issuer_key)
  end

  # call_id is a string key everywhere; it must stay within the UUID charset
  # (8-64 chars of hex digits and dashes) so no atom is ever created from
  # request input.
  @call_id_format ~r/^[0-9a-fA-F-]{8,64}$/

  defp valid_call_id?(call_id) when is_binary(call_id), do: Regex.match?(@call_id_format, call_id)
  defp valid_call_id?(_), do: false

  # Token.verify errors are atoms for known failures but can be opaque structs
  # (e.g. a Jason.DecodeError from a malformed token payload) — render either.
  defp token_error_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp token_error_reason(reason), do: inspect(reason)
end
