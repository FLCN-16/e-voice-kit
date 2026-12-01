# @e-voice-kit/agent

Node.js helpers for creating the HTTP/SSE agent endpoint used by E-Voice-Kit's server-side `BRAIN_MODE=http` bridge.

```ts
import { createAgentHandler } from "@e-voice-kit/agent";
import { createServer } from "node:http";

const handler = createAgentHandler({
  path: "/v1/voice/turn",
  authorize: request => request.headers.authorization === `Bearer ${process.env.AGENT_SHARED_SECRET}`,
  async *respond(turn, { signal }) {
    const result = await myAgent.stream({
      sessionId: turn.call_id,
      input: turn.transcript,
      metadata: turn.metadata,
      signal
    });
    for await (const text of result.textDeltas) yield { event: "token", text };
    yield { event: "turn_complete" };
  }
});

createServer(handler).listen(8080);
```

The handler validates E-Voice-Kit turn requests, optionally authorizes headers/query parameters, writes SSE events in the bridge format, and aborts the responder's `AbortSignal` when the HTTP client disconnects. Use the signal to cancel the in-flight LLM/tool work. The E-Voice-Kit server can send bearer auth, custom headers, and query parameters through its `BRAIN_AGENT_*` settings.

Pass a complete per-call `greeting` or optional `goodbye` string in the session configuration; E-Voice-Kit speaks the string as provided and does not interpolate names. Put any caller or assistant details your agent needs in the per-session `session_metadata` object; it is forwarded as `turn.metadata`. An agent may also stream a `goodbye` event with the complete `text`; E-Voice-Kit speaks it and then ends the call. If no goodbye is configured or TTS is unavailable, hangup is immediate.
