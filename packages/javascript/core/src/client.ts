import { decodeFrame, encodeFrame, MESSAGE_NAMES, TYPES } from "./protocol.ts";

export interface ClientOptions {
  endpoint: string;
  tokenProvider: (args: { room: string; identity: string }) => Promise<string | { token: string }> | string | { token: string };
  rtcConfiguration?: RTCConfiguration;
  WebSocket?: typeof WebSocket;
  RTCPeerConnection?: typeof RTCPeerConnection;
}
export interface ConnectOptions { room: string; identity: string; token?: string; }
export type ClientState = "disconnected" | "connecting" | "connected";
export type ClientEvent =
  | "state" | "connected" | "disconnected" | "track" | "connectionState" | "published"
  | "message" | "error" | "serverHello" | "serverReady" | "joined" | "left"
  | "participantJoined" | "participantLeft" | "sdpAnswer" | "iceCandidate"
  | "trackPublished" | "trackSubscribed" | "dataPacket" | "pong" | "unknownMessage"
  | "clientHello" | "clientReady" | "joinRoom" | "joinRoomResponse" | "leaveRoom"
  | "sdpOffer" | "trickleIce" | "publishTrack" | "unpublishTrack" | "subscribeTrack"
  | "unsubscribeTrack" | "ping";
export interface SignalingMessage { type: number; requestId: number; payload: Record<string, any>; }
export interface EVoiceKitError extends Error { code?: number; reason?: string; requestId?: number; }
interface PendingRequest { expectedTypes: number[]; timer: ReturnType<typeof setTimeout>; resolve: (payload: any) => void; reject: (error: Error) => void; }

/** Message types with active server handlers today. Other declared protocol types are reserved. */
export const SERVER_CAPABILITIES = Object.freeze({
  signalingHandshake: true, roomJoinLeave: true, ping: true, sdpOfferAnswer: true,
  trickleIce: true, publishAudioTrack: true, subscribeSingleAudioTrack: true,
  unpublishTrack: false, unsubscribeTrack: false, dataPackets: false,
  participantPresenceEvents: false, videoTracks: true
});

function signalingUrl(endpoint: string, token: string): string {
  const url = new URL(endpoint, globalThis.location?.href ?? "http://localhost");
  if (url.protocol === "https:") url.protocol = "wss:";
  else if (url.protocol === "http:") url.protocol = "ws:";
  if (url.protocol !== "ws:" && url.protocol !== "wss:") throw new TypeError("endpoint must use http(s) or ws(s)");
  url.searchParams.set("token", token);
  return url.toString();
}

/** Browser signaling and WebRTC media client for an E-Voice-Kit deployment. */
export class EVoiceKitClient {
  readonly endpoint: string;
  readonly tokenProvider: ClientOptions["tokenProvider"];
  readonly rtcConfiguration: RTCConfiguration;
  readonly WebSocketImpl: typeof WebSocket;
  readonly PeerConnectionImpl: typeof RTCPeerConnection;
  readonly listeners = new Map<string, Set<(value: any) => void>>();
  requestId = 0;
  state: ClientState = "disconnected";
  ws: WebSocket | null = null;
  pc: RTCPeerConnection | null = null;
  localStream: MediaStream | null = null;
  readonly pendingRequests = new Map<number, PendingRequest>();

  constructor(options: ClientOptions) {
    const { endpoint, tokenProvider, rtcConfiguration = { iceServers: [{ urls: "stun:stun.l.google.com:19302" }] }, WebSocket: WebSocketImpl = globalThis.WebSocket, RTCPeerConnection: PeerConnectionImpl = globalThis.RTCPeerConnection } = options;
    if (!endpoint) throw new TypeError("endpoint is required (for example, https://voice.example.com/rtc/v1)");
    if (typeof tokenProvider !== "function") throw new TypeError("tokenProvider is required and must return a short-lived join token");
    this.endpoint = endpoint;
    this.tokenProvider = tokenProvider;
    this.rtcConfiguration = rtcConfiguration;
    this.WebSocketImpl = WebSocketImpl;
    this.PeerConnectionImpl = PeerConnectionImpl;
    this.listeners = new Map();
    this.requestId = 0;
    this.state = "disconnected";
    this.ws = null;
    this.pc = null;
    this.localStream = null;
  }

  on(event: ClientEvent | (string & {}), listener: (value: any) => void): () => void {
    const listeners = this.listeners.get(event) ?? new Set();
    listeners.add(listener); this.listeners.set(event, listeners);
    return () => listeners.delete(listener);
  }

  emit(event: string, value?: any): void { for (const listener of this.listeners.get(event) ?? []) listener(value); }
  send(type: number, payload: Record<string, unknown>): number {
    if (!this.ws || this.ws.readyState !== 1) throw new Error("Signaling socket is not open");
    const requestId = ++this.requestId;
    this.ws.send(encodeFrame(type, payload, requestId));
    return requestId;
  }

  request(type: number, payload: Record<string, unknown>, expectedTypes: number | number[]): Promise<any> {
    const requestId = ++this.requestId;
    const expected = Array.isArray(expectedTypes) ? expectedTypes : [expectedTypes];
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pendingRequests.delete(requestId);
        reject(new Error(`Timed out waiting for signaling response to message ${type}`));
      }, 15000);
      this.pendingRequests.set(requestId, { expectedTypes: expected, timer, resolve, reject });
      try {
        if (!this.ws || this.ws.readyState !== 1) throw new Error("Signaling socket is not open");
        this.ws.send(encodeFrame(type, payload, requestId));
      } catch (error) {
        clearTimeout(timer); this.pendingRequests.delete(requestId); reject(error);
      }
    });
  }

  receive(message: SignalingMessage): void {
    this.emit("message", message);
    const eventName = MESSAGE_NAMES[message.type];
    if (eventName && message.type !== TYPES.error) {
      const camelName = eventName.charAt(0).toLowerCase() + eventName.slice(1);
      const mapped: Record<number, string> = {
        [TYPES.serverHello]: "serverHello", [TYPES.serverReady]: "serverReady",
        [TYPES.joinRoomResponse]: "joined", [TYPES.leaveRoom]: "left",
        [TYPES.participantJoined]: "participantJoined", [TYPES.participantLeft]: "participantLeft",
        [TYPES.sdpAnswer]: "sdpAnswer", [TYPES.trickleIce]: "iceCandidate",
        [TYPES.trackPublished]: "trackPublished", [TYPES.trackSubscribed]: "trackSubscribed",
        [TYPES.dataPacket]: "dataPacket", [TYPES.pong]: "pong"
      };
      this.emit(mapped[message.type] ?? camelName, message.payload);
    } else {
      this.emit("unknownMessage", message);
    }

    if (message.type === TYPES.error) {
      const error = Object.assign(new Error(message.payload.message || "E-Voice-Kit signaling error"), {
        code: message.payload.code, reason: message.payload.reason, requestId: message.requestId
      }) as EVoiceKitError;
      this.emit("error", error);
      const pending = this.pendingRequests.get(message.requestId);
      if (pending) { clearTimeout(pending.timer); this.pendingRequests.delete(message.requestId); pending.reject(error); }
      return;
    }

    const pending = this.pendingRequests.get(message.requestId);
    if (pending && pending.expectedTypes.includes(message.type)) {
      clearTimeout(pending.timer); this.pendingRequests.delete(message.requestId); pending.resolve(message.payload);
    }

    if (message.type === TYPES.trickleIce && this.pc && message.payload.candidate) {
      void this.pc.addIceCandidate({
        candidate: message.payload.candidate,
        sdpMid: message.payload.sdpMid ?? null,
        sdpMLineIndex: message.payload.sdpMLineIndex ?? null
      }).catch(error => this.emit("error", error));
    }
  }

  async connect({ room, identity, token }: ConnectOptions): Promise<this> {
    if (this.state !== "disconnected") throw new Error("Client is already connected");
    if (!room || !identity) throw new TypeError("room and identity are required");
    this.state = "connecting"; this.emit("state", this.state);
    try {
      const credential = token ?? await this.tokenProvider({ room, identity });
      const resolvedToken = typeof credential === "string" ? credential : credential?.token;
      if (!resolvedToken) throw new Error("tokenProvider must return a token string or { token }");
      await this.openSocket(resolvedToken);
      await this.handshake();
      const joined = await this.request(TYPES.joinRoom, { type: "join_room", room, identity, token: resolvedToken }, TYPES.joinRoomResponse);
      this.state = "connected"; this.emit("state", this.state);
      this.emit("connected", joined);
      return this;
    } catch (error) {
      this.cleanup(); this.state = "disconnected"; this.emit("state", this.state); throw error;
    }
  }

  openSocket(token: string): Promise<void> {
    if (!this.WebSocketImpl) throw new Error("WebSocket is unavailable in this environment");
    return new Promise<void>((resolve, reject) => {
      const ws = this.ws = new this.WebSocketImpl(signalingUrl(this.endpoint, token));
      ws.binaryType = "arraybuffer";
      ws.onopen = () => resolve();
      ws.onerror = () => reject(new Error("Unable to connect to E-Voice-Kit signaling"));
      ws.onclose = (event) => {
        if (this.state !== "disconnected") { this.cleanup(); this.state = "disconnected"; this.emit("state", this.state); this.emit("disconnected", event); }
      };
      ws.onmessage = (event) => {
        try {
          const message = decodeFrame(event.data);
          this.receive(message);
        } catch (cause) {
          const error = cause instanceof Error ? cause : new Error(String(cause));
          this.emit("error", error);
        }
      };
    });
  }

  async handshake(): Promise<void> {
    const serverHello = await this.request(TYPES.clientHello, {
      type: "client_hello", protocol_version: 1, client_encoders: ["none"], client_decoders: ["none"]
    }, TYPES.serverHello);
    await this.request(TYPES.clientReady, { type: "client_ready", negotiation_id: serverHello.negotiation_id }, TYPES.serverReady);
  }

  async publishMicrophone({ constraints = { audio: true } }: { constraints?: MediaStreamConstraints } = {}): Promise<MediaStream> {
    if (!globalThis.navigator?.mediaDevices?.getUserMedia) throw new Error("Microphone capture is unavailable in this environment");
    const stream = await globalThis.navigator.mediaDevices.getUserMedia(constraints);
    try { return await this.publishMediaStream(stream); }
    catch (error) { stream.getTracks().forEach(track => track.stop()); throw error; }
  }

  /** Publishes audio and video tracks over the room's WebRTC PeerConnection. */
  async publishMediaStream(stream: MediaStream): Promise<MediaStream> {
    if (this.state !== "connected") throw new Error("Join a room before publishing media");
    if (!this.PeerConnectionImpl) throw new Error("WebRTC is unavailable in this environment");
    if (this.pc) throw new Error("A PeerConnection is already active");
    const tracks = stream.getTracks().sort((left, right) => left.kind === right.kind ? 0 : left.kind === "audio" ? -1 : 1);
    if (tracks.length === 0) throw new Error("The media stream has no tracks to publish");
    const pc = this.pc = new this.PeerConnectionImpl(this.rtcConfiguration);
    pc.onicecandidate = ({ candidate }) => {
      if (candidate && this.ws?.readyState === 1) {
        this.send(TYPES.trickleIce, { type: "ice_candidate", candidate: candidate.candidate,
          sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex });
      }
    };
    pc.ontrack = event => this.emit("track", event);
    pc.onconnectionstatechange = () => this.emit("connectionState", pc.connectionState);

    try {
      for (const track of tracks) {
        const sender = pc.addTrack(track, stream);
        if (track.kind === "audio") {
          const transceiver = pc.getTransceivers().find(item => item.sender === sender);
          const pcmu = RTCRtpSender.getCapabilities("audio")?.codecs
            .filter(codec => codec.mimeType.toLowerCase() === "audio/pcmu") ?? [];
          if (pcmu.length === 0 || !transceiver?.setCodecPreferences) {
            throw new Error("This browser does not support selecting PCMU for the Sarvam audio pipeline");
          }
          transceiver.setCodecPreferences(pcmu);
        }
      }

      const offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      const response = await this.request(TYPES.sdpOffer, { type: "sdp_offer", sdp: offer.sdp }, TYPES.sdpAnswer);
      await pc.setRemoteDescription({ type: "answer", sdp: response.sdp });
      const published = await Promise.all(tracks.map(track => this.publishTrack({
        kind: track.kind,
        source: track.kind === "audio" ? "microphone" : "camera",
        payload_type: track.kind === "audio" ? 0 : 96
      })));
      this.localStream = new MediaStream(tracks);
      this.emit("published", published);
      return this.localStream;
    } catch (error) {
      pc.close();
      this.pc = null;
      throw error;
    }
  }

  async publishVideo({ constraints = { video: true, audio: true } }: { constraints?: MediaStreamConstraints } = {}): Promise<MediaStream> {
    if (!globalThis.navigator?.mediaDevices?.getUserMedia) throw new Error("Camera capture is unavailable in this environment");
    const stream = await globalThis.navigator.mediaDevices.getUserMedia(constraints);
    try { return await this.publishMediaStream(stream); }
    catch (error) { stream.getTracks().forEach(track => track.stop()); throw error; }
  }

  async publishTrack({ kind = "audio", source = "microphone", payload_type, ssrc }: { kind?: string; source?: string; payload_type?: number; ssrc?: number } = {}): Promise<any> {
    if (this.state !== "connected") throw new Error("Join a room before publishing a track");
    const payload: Record<string, unknown> = { type: "publish_track", kind, source };
    if (payload_type !== undefined) payload.payload_type = payload_type;
    if (ssrc !== undefined) payload.ssrc = ssrc;
    return this.request(TYPES.publishTrack, payload, TYPES.trackPublished);
  }

  async subscribeTrack(trackSid: string): Promise<any> {
    if (this.state !== "connected") throw new Error("Join a room before subscribing to a track");
    if (!trackSid) throw new TypeError("trackSid is required");
    return this.request(TYPES.subscribeTrack, { type: "subscribe_track", track_sid: trackSid }, TYPES.trackSubscribed);
  }

  async ping(timestamp = Date.now()): Promise<any> {
    if (this.state !== "connected") throw new Error("Join a room before sending a ping");
    return this.request(TYPES.ping, { type: "ping", timestamp }, TYPES.pong);
  }

  /** Sends a raw protocol message for integrations; availability depends on active server handlers. */
  sendMessage(type: number, payload: Record<string, unknown>): number { return this.send(type, payload); }

  async leave(): Promise<void> {
    if (this.state === "connected" && this.ws?.readyState === 1) {
      try { await this.request(TYPES.leaveRoom, { type: "leave_room" }, TYPES.leaveRoom); } catch { /* close locally if signaling has already failed */ }
    }
    this.disconnect();
  }

  disconnect(): void {
    this.cleanup(); this.state = "disconnected"; this.emit("state", this.state); this.emit("disconnected");
  }

  cleanup(): void {
    for (const [requestId, pending] of this.pendingRequests) {
      clearTimeout(pending.timer); pending.reject(new Error("Signaling connection closed")); this.pendingRequests.delete(requestId);
    }
    this.localStream?.getTracks().forEach(track => track.stop()); this.localStream = null;
    this.pc?.close(); this.pc = null;
    const ws = this.ws; this.ws = null;
    if (ws && ws.readyState < 2) ws.close();
  }
}
