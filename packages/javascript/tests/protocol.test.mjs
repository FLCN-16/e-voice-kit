import test from "node:test";
import assert from "node:assert/strict";
import { decodeFrame, encodeFrame, TYPES } from "../core/src/protocol.ts";

test("EVK1 encoding round-trips message type, request id, and JSON payload", () => {
  const bytes = encodeFrame(TYPES.joinRoom, { type: "join_room", room: "demo" }, 42);
  const decoded = decodeFrame(bytes.buffer);
  assert.equal(decoded.type, TYPES.joinRoom);
  assert.equal(decoded.requestId, 42);
  assert.deepEqual(decoded.payload, { type: "join_room", room: "demo" });
  assert.equal(bytes.byteLength, 28 + new TextEncoder().encode(JSON.stringify(decoded.payload)).byteLength);
});

test("EVK1 decoder rejects malformed headers and truncated frames", () => {
  assert.throws(() => decodeFrame(new ArrayBuffer(5)), /Invalid EVK1 frame/);
  const frame = encodeFrame(TYPES.ping, { timestamp: 1 });
  frame[0] = 0;
  assert.throws(() => decodeFrame(frame.buffer), /Invalid EVK1 magic/);
  const mismatch = encodeFrame(TYPES.ping, {});
  mismatch[12] += 1;
  assert.throws(() => decodeFrame(mismatch.buffer), /malformed EVK1/);
});
