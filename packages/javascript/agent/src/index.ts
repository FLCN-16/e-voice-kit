import type { IncomingMessage, ServerResponse } from "node:http";

export interface AgentTurnRequest {
  event: "user_turn";
  channel: "voice";
  call_id: string;
  turn_id: string;
  turn_number: number;
  transcript: string;
  confidence?: number;
  timestamp?: number;
  tenant_id?: string;
  assistant_id?: string;
  caller_number?: string;
  dialed_number?: string;
  context?: unknown;
  metadata?: Record<string, unknown>;
  [key: string]: unknown;
}

export type AgentEvent =
  | { event: "token" | "filler" | "greeting" | "goodbye"; text: string }
  | { event: "turn_complete" }
  | { event: "action"; action: string; payload?: Record<string, unknown> }
  | { event: "reconfigure"; [key: string]: unknown }
  | { event: "end_call" }
  | { event: "error"; message: string };

export interface AgentContext {
  /** Aborted when E-Voice-Kit closes the HTTP stream, such as on caller interruption. */
  signal: AbortSignal;
}

export type AgentResponder = (
  turn: AgentTurnRequest,
  context: AgentContext
) => AsyncIterable<AgentEvent> | Promise<AsyncIterable<AgentEvent>>;

export interface AgentHandlerOptions {
  respond: AgentResponder;
  /** Validate shared secrets, signatures, query parameters, or other request credentials. */
  authorize?: (request: IncomingMessage, turn: AgentTurnRequest) => boolean | Promise<boolean>;
  /** Defaults to 1 MiB. */
  maxRequestBytes?: number;
  /** Optional pathname restriction; query parameters do not affect the match. */
  path?: string;
}

const EVENT_NAMES = new Set(["token", "filler", "greeting", "goodbye", "turn_complete", "action", "reconfigure", "end_call", "error"]);

/** Encode one E-Voice-Kit HTTP-agent event as a Server-Sent Event frame. */
export function encodeAgentEvent(event: AgentEvent): string {
  if (!event || !EVENT_NAMES.has(event.event)) throw new TypeError("Unsupported E-Voice-Kit agent event");
  return `event: ${event.event}\ndata: ${JSON.stringify(event)}\n\n`;
}

/**
 * Create a Node HTTP handler compatible with EVoiceKit.Clients.HTTPAgent.
 * Mount this handler at the same URL configured by BRAIN_AGENT_URL.
 */
export function createAgentHandler({ respond, authorize, maxRequestBytes = 1024 * 1024, path }: AgentHandlerOptions) {
  if (typeof respond !== "function") throw new TypeError("respond must be a function");

  return async function eVoiceKitAgentHandler(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (request.method !== "POST") {
      response.writeHead(405, { "content-type": "application/json", allow: "POST" });
      response.end(JSON.stringify({ error: "method_not_allowed" }));
      return;
    }

    if (path && new URL(request.url ?? "/", "http://localhost").pathname !== path) {
      response.writeHead(404, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: "not_found" }));
      return;
    }

    let turn: AgentTurnRequest;
    try {
      const chunks: Buffer[] = [];
      let size = 0;
      for await (const chunk of request) {
        const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
        size += buffer.byteLength;
        if (size > maxRequestBytes) {
          response.writeHead(413, { "content-type": "application/json" });
          response.end(JSON.stringify({ error: "request_too_large" }));
          return;
        }
        chunks.push(buffer);
      }
      const body: unknown = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      if (!isTurnRequest(body)) {
        response.writeHead(400, { "content-type": "application/json" });
        response.end(JSON.stringify({ error: "invalid_turn_request" }));
        return;
      }
      turn = body;
    } catch {
      if (!response.headersSent) response.writeHead(400, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: "invalid_json" }));
      return;
    }

    try {
      if (authorize && !(await authorize(request, turn))) {
        response.writeHead(401, { "content-type": "application/json" });
        response.end(JSON.stringify({ error: "unauthorized" }));
        return;
      }
    } catch {
      response.writeHead(401, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: "unauthorized" }));
      return;
    }

    const controller = new AbortController();
    const abortIfDisconnected = () => {
      if (!response.writableEnded && !controller.signal.aborted) controller.abort(new Error("E-Voice-Kit client disconnected"));
    };
    request.once("aborted", abortIfDisconnected);
    response.once("close", abortIfDisconnected);

    response.writeHead(200, {
      "content-type": "text/event-stream; charset=utf-8",
      "cache-control": "no-cache, no-transform",
      "x-content-type-options": "nosniff"
    });
    response.flushHeaders();

    try {
      const events = await respond(turn, { signal: controller.signal });
      for await (const event of events) {
        if (controller.signal.aborted) break;
        response.write(encodeAgentEvent(event));
      }
      if (!controller.signal.aborted && !response.writableEnded) response.end();
    } catch (error) {
      if (!controller.signal.aborted && !response.writableEnded) {
        response.write(encodeAgentEvent({ event: "error", message: error instanceof Error ? error.message : String(error) }));
        response.end();
      }
    } finally {
      request.off("aborted", abortIfDisconnected);
      response.off("close", abortIfDisconnected);
    }
  };
}

function isTurnRequest(value: unknown): value is AgentTurnRequest {
  if (!value || typeof value !== "object") return false;
  const turn = value as Record<string, unknown>;
  return turn.event === "user_turn" && turn.channel === "voice" &&
    typeof turn.call_id === "string" && typeof turn.turn_id === "string" &&
    typeof turn.turn_number === "number" && typeof turn.transcript === "string";
}
