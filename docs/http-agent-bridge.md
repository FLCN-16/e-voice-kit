# HTTP streaming agent bridge

Use `BRAIN_MODE=http` when an external service owns conversation state and exposes an HTTP endpoint that streams a response for each user turn. E-Voice-Kit sends one JSON `POST` after STT detects a completed utterance, then consumes Server-Sent Events (SSE) from the response and forwards spoken text to the configured TTS provider.

The HTTP request originates from the E-Voice-Kit server. The endpoint and its credentials are never sent to browser clients.

## Configuration

```bash
BRAIN_MODE=http
BRAIN_AGENT_URL=https://agent.example.com/v1/voice/turn
BRAIN_AGENT_API_KEY=replace-with-a-server-side-secret
BRAIN_AGENT_TIMEOUT=120000
```

`BRAIN_AGENT_API_KEY` is sent as `Authorization: Bearer ...`. A call may override the URL/key with `:agent_url` / `:agent_api_key` options. The server also adds the following headers:

```text
Accept: text/event-stream
Content-Type: application/json
```

Supply additional headers as JSON in `BRAIN_AGENT_HEADERS_JSON`, for example `{"x-workspace":"acme","x-agent-version":"v2"}`. Use `BRAIN_AGENT_QUERY_JSON` for URL query parameters, for example `{"workspace":"acme","mode":"voice"}`. Existing query parameters in `BRAIN_AGENT_URL` are preserved; configured values with the same key replace them. Per-call `:agent_headers` and `:agent_query_params` options override the application settings. Custom `Authorization` headers replace the bearer header.

For a Node.js service, [`@e-voice-kit/agent`](../packages/javascript/agent/README.md) provides `createAgentHandler`, SSE encoding, optional request authorization, and cancellation via `AbortSignal`.

## Request body

Each completed turn produces a request similar to:

```json
{
  "event": "user_turn",
  "channel": "voice",
  "call_id": "call_abc123",
  "turn_id": "call_abc123:2",
  "turn_number": 2,
  "transcript": "Can you check my latest invoice?",
  "confidence": 1.0,
  "timestamp": 1764590400000,
  "tenant_id": "tenant_acme",
  "assistant_id": "billing_assistant",
  "caller_number": "+15551234567",
  "dialed_number": "+15557654321",
  "metadata": {"user_name":"Maya Chen","assistant_name":"Ava"}
}
```

Optional metadata is omitted when it is not supplied. `call_id` is stable for the call; `turn_id` uniquely identifies a request. The agent should use these identifiers to load and update its conversation state. If it is stateless, supply any needed context in the per-call `:agent_context` option; the SDK sends it as the request's `context` field.

## SSE response events

Return `Content-Type: text/event-stream` and stream one JSON object per SSE event. Text chunks are forwarded to TTS as they arrive.

```text
event: token
data: {"text":"I found your latest invoice. "}

event: token
data: {"text":"It was issued on November 28."}

event: turn_complete
data: {"event":"turn_complete"}

```

Supported events:

| Event | JSON fields | E-Voice-Kit behavior |
|---|---|---|
| `token` | `text` | Sends streamed assistant text to TTS |
| `filler` | `text` | Speaks an immediate filler phrase |
| `greeting` | `text` | Speaks a greeting |
| `goodbye` | `text` | Speaks the goodbye, then ends the call |
| `turn_complete` | none | Marks the agent turn complete |
| `action` | `action`, optional `payload` | Routes `hangup` and `transfer` to the telephony session; other actions are logged |
| `reconfigure` | supported call config fields | Applies the session's existing reconfiguration behavior |
| `end_call` | none | Speaks the configured optional goodbye, then hangs up |
| `error` | `message` or `error` | Logs the agent error |

The event name can be provided as the SSE `event:` name or as JSON `event`; a JSON event name takes precedence. Every event's `data:` must be a JSON object. The response must use HTTP 2xx. E-Voice-Kit sends `turn_complete` after the stream ends if the agent did not send one.

Set complete `greeting` and optional `goodbye` strings in the per-call session configuration; E-Voice-Kit speaks them as provided and does not interpolate names. Pass arbitrary per-session details in `:session_metadata`; they are forwarded unchanged in `turn.metadata`. If no goodbye is configured, an `end_call` event hangs up immediately.

## Cancellation and errors

If the caller interrupts, speaks a new turn, or hangs up, E-Voice-Kit cancels the active HTTP stream. The agent should treat a disconnected response as cancellation and stop its upstream model/tool work. If the service cannot cancel work on disconnect, add its own cancellation endpoint keyed by `turn_id`; this bridge does not currently issue a separate cancellation request.

Non-2xx status, stream failures, and malformed events are logged. An HTTP agent request is not automatically retried because replaying a conversational turn may duplicate agent actions. The agent should make side effects idempotent using `turn_id`.

## Choosing HTTP or WebSocket mode

HTTP/SSE is intended for turn-based agents: one transcript in, streamed response out. Keep WebSocket `BRAIN_MODE=bridge` if the agent requires unsolicited server messages or ongoing bidirectional control while no turn request is active. Both modes run server-to-server; neither is the browser WebRTC connector.
