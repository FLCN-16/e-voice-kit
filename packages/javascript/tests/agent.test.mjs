import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createAgentHandler, encodeAgentEvent } from "../agent/src/index.ts";

async function withServer(handler, run) {
  const server = createServer(handler);
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  try { await run(`http://127.0.0.1:${address.port}`); }
  finally {
    server.closeAllConnections?.();
    await new Promise(resolve => server.close(resolve));
  }
}

test("encodes supported agent events as SSE frames", () => {
  assert.equal(encodeAgentEvent({ event: "token", text: "Hello." }), 'event: token\ndata: {"event":"token","text":"Hello."}\n\n');
  assert.match(encodeAgentEvent({ event: "goodbye", text: "Goodbye, Maya." }), /event: goodbye/);
  assert.throws(() => encodeAgentEvent({ event: "not_supported" }), /Unsupported/);
});

test("Node agent handler authorizes requests and streams compatible SSE", async () => {
  await withServer(createAgentHandler({
    path: "/turn",
    authorize: (request, turn) => request.headers.authorization === "Bearer secret" && turn.transcript === "Hi",
    async *respond(turn) {
      yield { event: "token", text: `You said ${turn.transcript}.` };
      yield { event: "turn_complete" };
    }
  }), async baseUrl => {
    const response = await fetch(`${baseUrl}/turn?tenant=acme`, {
      method: "POST",
      headers: { authorization: "Bearer secret", "content-type": "application/json" },
      body: JSON.stringify({ event: "user_turn", channel: "voice", call_id: "c1", turn_id: "c1:1", turn_number: 1, transcript: "Hi" })
    });
    assert.equal(response.status, 200);
    assert.match(response.headers.get("content-type"), /text\/event-stream/);
    const body = await response.text();
    assert.match(body, /event: token\ndata: \{"event":"token","text":"You said Hi\."\}/);
    assert.match(body, /event: turn_complete/);
  });
});

test("Node agent handler returns 401 when authorization fails", async () => {
  await withServer(createAgentHandler({
    authorize: () => false,
    async *respond() { yield { event: "turn_complete" }; }
  }), async baseUrl => {
    const response = await fetch(baseUrl, {
      method: "POST",
      body: JSON.stringify({ event: "user_turn", channel: "voice", call_id: "c1", turn_id: "c1:1", turn_number: 1, transcript: "Hi" })
    });
    assert.equal(response.status, 401);
  });
});

test("Node agent handler aborts responder when E-Voice-Kit disconnects", async () => {
  let onAbort;
  const aborted = new Promise(resolve => { onAbort = resolve; });
  const handler = createAgentHandler({
    async *respond(_turn, { signal }) {
      signal.addEventListener("abort", onAbort, { once: true });
      yield { event: "token", text: "First chunk." };
      await new Promise(resolve => signal.addEventListener("abort", resolve, { once: true }));
    }
  });
  await withServer(handler, async baseUrl => {
    const response = await fetch(baseUrl, {
      method: "POST",
      body: JSON.stringify({ event: "user_turn", channel: "voice", call_id: "c1", turn_id: "c1:1", turn_number: 1, transcript: "Hi" })
    });
    const reader = response.body.getReader();
    await reader.read();
    await reader.cancel();
    await Promise.race([aborted, new Promise((_, reject) => setTimeout(() => reject(new Error("abort timed out")), 2000))]);
  });
});
