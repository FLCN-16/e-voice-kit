import test from "node:test";
import assert from "node:assert/strict";
import { EVoiceKitClient } from "../core/src/client.ts";
import { decodeFrame, encodeFrame, MESSAGE_NAMES, TYPES } from "../core/src/protocol.ts";

class MockWebSocket {
  static instances = [];
  readyState = 0;
  binaryType = "";
  sent = [];
  constructor(url) {
    this.url = url;
    MockWebSocket.instances.push(this);
    queueMicrotask(() => { this.readyState = 1; this.onopen?.({}); });
  }
  send(data) {
    this.sent.push(data);
    const { type, requestId } = decodeFrame(data.buffer);
    const respond = (type, payload) => this.onmessage?.({ data: encodeFrame(type, payload, requestId).buffer });
    if (type === TYPES.clientHello) respond(TYPES.serverHello, { type: "server_hello", negotiation_id: "neg-1" });
    if (type === TYPES.clientReady) respond(TYPES.serverReady, { type: "server_ready", status: "active" });
    if (type === TYPES.joinRoom) respond(TYPES.joinRoomResponse, { type: "join_room_response", status: "joined", room: "demo" });
    if (type === TYPES.ping) respond(TYPES.pong, { type: "pong", timestamp: 123 });
    if (type === TYPES.subscribeTrack) respond(TYPES.trackSubscribed, { type: "track_subscribed", status: "subscribed", track_sid: "track-1" });
    if (type === TYPES.publishTrack) respond(TYPES.trackPublished, { type: "track_published", track_sid: "track-2", kind: "audio" });
    if (type === TYPES.leaveRoom) respond(TYPES.leaveRoom, { type: "left_room", status: "ok" });
  }
  close() { this.readyState = 3; this.onclose?.({ code: 1000 }); }
}

test("client obtains a backend token and completes EVK1 handshake and room join", async () => {
  MockWebSocket.instances.length = 0;
  const tokenProvider = async ({ room, identity }) => {
    assert.deepEqual({ room, identity }, { room: "demo", identity: "browser-1" });
    return { token: "short-lived-token" };
  };
  const client = new EVoiceKitClient({ endpoint: "https://voice.example.test/rtc/v1", tokenProvider, WebSocket: MockWebSocket });
  const events = [];
  client.on("connected", data => events.push(data));

  await client.connect({ room: "demo", identity: "browser-1" });

  const socket = MockWebSocket.instances[0];
  assert.equal(new URL(socket.url).searchParams.get("token"), "short-lived-token");
  assert.deepEqual(socket.sent.map(frame => decodeFrame(frame.buffer).type), [TYPES.clientHello, TYPES.clientReady, TYPES.joinRoom]);
  assert.equal(client.state, "connected");
  assert.deepEqual(events, [{ type: "join_room_response", status: "joined", room: "demo" }]);
  assert.deepEqual(await client.ping(123), { type: "pong", timestamp: 123 });
  assert.deepEqual(await client.publishTrack(), { type: "track_published", track_sid: "track-2", kind: "audio" });
  assert.deepEqual(await client.subscribeTrack("track-1"), { type: "track_subscribed", status: "subscribed", track_sid: "track-1" });
  await client.leave();
  assert.equal(client.state, "disconnected");
});

test("client rejects invalid configuration and token-provider failures", async () => {
  assert.throws(() => new EVoiceKitClient({ tokenProvider: () => "token" }), /endpoint is required/);
  const client = new EVoiceKitClient({ endpoint: "https://voice.example.test/rtc/v1", tokenProvider: async () => { throw new Error("backend unavailable"); }, WebSocket: MockWebSocket });
  await assert.rejects(client.connect({ room: "demo", identity: "browser-1" }), /backend unavailable/);
  assert.equal(client.state, "disconnected");
});

test("client emits raw and named events for every declared protocol message type", () => {
  const client = new EVoiceKitClient({ endpoint: "https://voice.example.test/rtc/v1", tokenProvider: () => "token", WebSocket: MockWebSocket });
  const raw = [];
  const named = [];
  client.on("message", message => raw.push(message.type));
  for (const [type, name] of Object.entries(MESSAGE_NAMES)) {
    const eventName = ({ joinRoomResponse: "joined", leaveRoom: "left", trickleIce: "iceCandidate" })[name] ?? name;
    client.on(eventName, payload => named.push([Number(type), payload?.marker, payload instanceof Error]));
    client.receive({ type: Number(type), requestId: 0, payload: { marker: "seen" } });
  }
  assert.equal(raw.length, Object.keys(MESSAGE_NAMES).length);
  assert.equal(named.length, Object.keys(MESSAGE_NAMES).length);
  assert.equal(named.find(([type]) => type === TYPES.error)?.[2], true); // Errors use normalized Error instances.
});
