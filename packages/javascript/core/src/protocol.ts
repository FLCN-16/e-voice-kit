const HEADER_SIZE = 28;
const TYPES = Object.freeze({
  clientHello: 1, serverHello: 2, clientReady: 3, serverReady: 4,
  joinRoom: 10, joinRoomResponse: 11, leaveRoom: 12, participantJoined: 13, participantLeft: 14,
  sdpOffer: 20, sdpAnswer: 21, trickleIce: 22,
  publishTrack: 30, trackPublished: 31, unpublishTrack: 32, subscribeTrack: 33,
  trackSubscribed: 34, unsubscribeTrack: 35, dataPacket: 40, ping: 50, pong: 51, error: 99
});

export const MESSAGE_NAMES: Readonly<Record<number, string>> = Object.freeze(Object.fromEntries(
  Object.entries(TYPES).map(([name, type]) => [type, name])
));

export function encodeFrame(type: number, payload: Record<string, unknown> = {}, requestId: number | bigint = 0): Uint8Array {
  const body = new TextEncoder().encode(JSON.stringify(payload));
  const frame = new Uint8Array(HEADER_SIZE + body.length);
  frame.set([0x45, 0x56, 0x4b, 0x31]);
  const view = new DataView(frame.buffer);
  view.setUint8(4, 1); view.setUint8(5, 0); view.setUint8(6, 0); view.setUint8(7, HEADER_SIZE);
  view.setUint16(8, type); view.setUint16(10, 0);
  view.setUint32(12, body.length); view.setUint32(16, body.length);
  view.setBigUint64(20, BigInt(requestId));
  frame.set(body, HEADER_SIZE);
  return frame;
}

export function decodeFrame(buffer: ArrayBuffer) {
  if (!(buffer instanceof ArrayBuffer) || buffer.byteLength < HEADER_SIZE) throw new Error("Invalid EVK1 frame");
  const bytes = new Uint8Array(buffer);
  if (bytes[0] !== 0x45 || bytes[1] !== 0x56 || bytes[2] !== 0x4b || bytes[3] !== 0x31) throw new Error("Invalid EVK1 magic");
  const view = new DataView(buffer);
  const wireLength = view.getUint32(12);
  if (view.getUint8(4) !== 1 || view.getUint8(7) !== HEADER_SIZE || view.getUint16(10) !== 0 ||
      (view.getUint8(5) & 1) || view.getUint8(6) !== 0 || wireLength !== buffer.byteLength - HEADER_SIZE ||
      wireLength !== view.getUint32(16)) throw new Error("Unsupported or malformed EVK1 frame");
  const payload = JSON.parse(new TextDecoder().decode(bytes.subarray(HEADER_SIZE)));
  return { type: view.getUint16(8), requestId: Number(view.getBigUint64(20)), payload };
}

export { TYPES };
