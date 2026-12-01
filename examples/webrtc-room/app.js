const TYPES = {
  clientHello: 1,
  serverHello: 2,
  clientReady: 3,
  serverReady: 4,
  joinRoom: 10,
  joinRoomResponse: 11,
  leaveRoom: 12,
  sdpOffer: 20,
  sdpAnswer: 21,
  trickleIce: 22,
  publishTrack: 30,
  trackPublished: 31,
  subscribeTrack: 33,
  trackSubscribed: 34,
  error: 99,
};

const status = document.querySelector("#status");
const joinButton = document.querySelector("#join");
const leaveButton = document.querySelector("#leave");
const subscribeButton = document.querySelector("#subscribe");
const getTokenButton = document.querySelector("#get-token");
const tokenInput = document.querySelector("#token");
const transcript = document.querySelector("#transcript");
const remoteAudio = document.querySelector("#remote-audio");
let socket;
let voiceSocket;
let peer;
let microphone;
let audioContext;
let micSource;
let captureNode;
let mutedOutput;
let playbackTime = 0;
let endCallScheduled = false;
const playbackSources = new Set();
let localCandidates = [];
let remoteCandidates = [];
let requestId = 0;
const pending = new Map();

function setStatus(message) {
  status.textContent = message;
}

function encodeFrame(type, payload, id = ++requestId) {
  const body = new TextEncoder().encode(JSON.stringify(payload));
  const frame = new ArrayBuffer(28 + body.length);
  const view = new DataView(frame);
  const bytes = new Uint8Array(frame);
  bytes.set([0x45, 0x56, 0x4b, 0x31], 0); // EVK1
  view.setUint8(4, 1); // envelope version
  view.setUint8(5, 0); // uncompressed, non-control
  view.setUint8(6, 0); // NONE
  view.setUint8(7, 28); // header length
  view.setUint16(8, type, false);
  view.setUint16(10, 0, false);
  view.setUint32(12, body.length, false);
  view.setUint32(16, body.length, false);
  view.setBigUint64(20, BigInt(id), false);
  bytes.set(body, 28);
  return { frame, id };
}

async function decodeFrame(data) {
  const buffer = data instanceof Blob ? await data.arrayBuffer() : data;
  if (!(buffer instanceof ArrayBuffer) || buffer.byteLength < 28) throw new Error("Invalid EVK1 frame");
  const view = new DataView(buffer);
  const bytes = new Uint8Array(buffer, 0, 4);
  if (String.fromCharCode(...bytes) !== "EVK1" || view.getUint8(4) !== 1) throw new Error("Unsupported signaling envelope");
  if ((view.getUint8(5) & 1) !== 0 || view.getUint8(6) !== 0) throw new Error("This example negotiates uncompressed signaling only");
  const length = view.getUint32(12, false);
  if (length !== buffer.byteLength - 28) throw new Error("Signaling payload length mismatch");
  return {
    type: view.getUint16(8, false),
    id: Number(view.getBigUint64(20, false)),
    payload: JSON.parse(new TextDecoder().decode(new Uint8Array(buffer, 28))),
  };
}

function send(type, payload = {}) {
  if (!socket || socket.readyState !== WebSocket.OPEN) throw new Error("Signaling socket is not open");
  const { frame } = encodeFrame(type, payload);
  socket.send(frame);
}

async function fetchDemoToken() {
  const origin = document.querySelector("#server").value.trim().replace(/\/$/, "");
  setStatus("Requesting a short-lived demo room token…");
  const response = await fetch(`${origin}/rtc/v1/demo-token`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: "{}",
  });
  const result = await response.json().catch(() => ({}));
  if (!response.ok || !result.token) {
    throw new Error(result.error || `Demo token request failed (${response.status})`);
  }
  tokenInput.value = result.token;
  setStatus(`Demo token ready for room “${result.room}” (${Math.floor(result.expires_in / 60)} minutes).`);
  return result.token;
}

function appendTranscript(speaker, text) {
  const current = transcript.textContent === "Your conversation will appear here." ? "" : transcript.textContent;
  transcript.textContent = `${current}${current ? "\n" : ""}${speaker}: ${text}`;
}

function decodeUlaw(byte) {
  const value = (~byte) & 0xff;
  const sign = value & 0x80;
  const exponent = (value >> 4) & 0x07;
  const mantissa = value & 0x0f;
  let sample = ((mantissa << 3) + 0x84) << exponent;
  sample -= 0x84;
  if (sign) sample = -sample;
  return sample / 32768;
}

function playUlaw(data) {
  if (!audioContext || !(data instanceof ArrayBuffer) || data.byteLength === 0) return;
  const bytes = new Uint8Array(data);
  const buffer = audioContext.createBuffer(1, bytes.length, 8000);
  const samples = buffer.getChannelData(0);
  for (let i = 0; i < bytes.length; i += 1) samples[i] = decodeUlaw(bytes[i]);

  const source = audioContext.createBufferSource();
  source.buffer = buffer;
  source.connect(audioContext.destination);
  const startAt = Math.max(audioContext.currentTime + 0.015, playbackTime);
  source.start(startAt);
  playbackTime = startAt + buffer.duration;
  playbackSources.add(source);
  source.onended = () => playbackSources.delete(source);
}

function stopPlayback() {
  for (const source of playbackSources) {
    try { source.stop(); } catch (_) { /* already stopped */ }
  }
  playbackSources.clear();
  if (audioContext) playbackTime = audioContext.currentTime;
}

function onVoiceMessage(event) {
  if (typeof event.data !== "string") {
    if (event.data instanceof ArrayBuffer) playUlaw(event.data);
    else if (event.data instanceof Blob) event.data.arrayBuffer().then(playUlaw);
    return;
  }

  try {
    const message = JSON.parse(event.data);
    if (message.type === "agent_ready") {
      setStatus(`Sarvam agent ready · ${message.language} · ${message.speaker}`);
    } else if (message.type === "transcript") {
      appendTranscript("You", message.text);
      setStatus("Thinking…");
    } else if (message.type === "barge_in") {
      stopPlayback();
      setStatus("Interrupted · listening");
    } else if (message.type === "speech_started") {
      setStatus("Listening…");
    } else if (message.type === "audio_complete") {
      setStatus("Listening…");
    } else if (message.type === "ending_call") {
      setStatus("The agent is saying goodbye…");
    } else if (message.type === "end_call") {
      if (!endCallScheduled) {
        endCallScheduled = true;
        const remainingAudioMs = audioContext
          ? Math.max(0, (playbackTime - audioContext.currentTime) * 1000)
          : 0;
        setStatus("Goodbye · disconnecting…");
        window.setTimeout(() => disconnect(), remainingAudioMs + 250);
      }
    } else if (message.type === "provider_error") {
      setStatus("A Sarvam provider disconnected. Check the server logs and API key.");
    }
  } catch (error) {
    setStatus(`Voice event error: ${error.message}`);
  }
}

function request(type, responseType, payload = {}, timeoutMs = 12000) {
  const { frame, id } = encodeFrame(type, payload);
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`Timed out waiting for signaling response ${responseType}`));
    }, timeoutMs);
    pending.set(id, { responseType, resolve, reject, timer });
    socket.send(frame);
  });
}

async function onSignalingMessage(event) {
  try {
    const message = await decodeFrame(event.data);
    if (message.type === TYPES.trickleIce) {
      if (peer && message.payload.candidate) {
        if (peer.remoteDescription) await peer.addIceCandidate(message.payload);
        else remoteCandidates.push(message.payload);
      }
      return;
    }
    const waiter = pending.get(message.id);
    if (waiter && (message.type === waiter.responseType || message.type === TYPES.error)) {
      clearTimeout(waiter.timer);
      pending.delete(message.id);
      if (message.type === TYPES.error) waiter.reject(new Error(message.payload.message || message.payload.reason || "Signaling error"));
      else waiter.resolve(message.payload);
      return;
    }
    if (message.type === TYPES.error) setStatus(`Server error: ${message.payload.message || message.payload.reason}`);
  } catch (error) {
    setStatus(`Signaling error: ${error.message}`);
  }
}

function openSocket(url) {
  return new Promise((resolve, reject) => {
    socket = new WebSocket(url);
    socket.binaryType = "arraybuffer";
    socket.onmessage = onSignalingMessage;
    socket.onopen = resolve;
    socket.onerror = () => reject(new Error("Could not open signaling WebSocket"));
    socket.onclose = () => {
      for (const waiter of pending.values()) {
        clearTimeout(waiter.timer);
        waiter.reject(new Error("Signaling socket closed"));
      }
      pending.clear();
    };
  });
}

function openVoiceSocket(url) {
  return new Promise((resolve, reject) => {
    voiceSocket = new WebSocket(url);
    voiceSocket.binaryType = "arraybuffer";
    voiceSocket.onmessage = onVoiceMessage;
    voiceSocket.onopen = resolve;
    voiceSocket.onerror = () => reject(new Error("Could not open Sarvam voice WebSocket"));
    voiceSocket.onclose = () => {
      if (joinButton.disabled) setStatus("Sarvam voice connection closed");
    };
  });
}

async function prepareAudio(microphoneStream) {
  audioContext = new AudioContext({ sampleRate: 8000 });
  await audioContext.audioWorklet.addModule(new URL("audio-capture-worklet.js", document.baseURI));
  await audioContext.resume();
  micSource = audioContext.createMediaStreamSource(microphoneStream);
  captureNode = new AudioWorkletNode(audioContext, "g711-ulaw-capture");
  mutedOutput = audioContext.createGain();
  mutedOutput.gain.value = 0;
  captureNode.port.onmessage = (message) => {
    if (voiceSocket?.readyState === WebSocket.OPEN && voiceSocket.bufferedAmount < 6400) {
      voiceSocket.send(message.data);
    }
  };
  micSource.connect(captureNode);
  captureNode.connect(mutedOutput).connect(audioContext.destination);
}

async function connect() {
  joinButton.disabled = true;
  const origin = document.querySelector("#server").value.trim().replace(/\/$/, "");
  const token = tokenInput.value.trim() || await fetchDemoToken();
  const wsOrigin = origin.replace(/^http/, "ws");
  await openSocket(`${wsOrigin}/rtc/v1?token=${encodeURIComponent(token)}`);
  setStatus("WebSocket connected; negotiating signaling protocol…");

  const hello = await request(TYPES.clientHello, TYPES.serverHello, {
    protocol_version: 1,
    client_encoders: ["none"],
    client_decoders: ["none"],
  });
  await request(TYPES.clientReady, TYPES.serverReady, { negotiation_id: hello.negotiation_id });
  await request(TYPES.joinRoom, TYPES.joinRoomResponse, {});
  setStatus("Joined room; requesting microphone…");

  microphone = await navigator.mediaDevices.getUserMedia({ audio: true, video: false });
  peer = new RTCPeerConnection({ iceServers: [{ urls: "stun:stun.l.google.com:19302" }] });
  peer.ontrack = (event) => {
    remoteAudio.srcObject = event.streams[0] || new MediaStream([event.track]);
  };
  peer.onicecandidate = (event) => {
    if (event.candidate && socket?.readyState === WebSocket.OPEN) {
      if (peer.remoteDescription) send(TYPES.trickleIce, event.candidate.toJSON());
      else localCandidates.push(event.candidate.toJSON());
    }
  };
  for (const track of microphone.getTracks()) peer.addTrack(track, microphone);

  const offer = await peer.createOffer();
  await peer.setLocalDescription(offer);
  const answer = await request(TYPES.sdpOffer, TYPES.sdpAnswer, { sdp: offer.sdp });
  await peer.setRemoteDescription({ type: "answer", sdp: answer.sdp });
  localCandidates.forEach((candidate) => send(TYPES.trickleIce, candidate));
  localCandidates = [];
  for (const candidate of remoteCandidates) await peer.addIceCandidate(candidate);
  remoteCandidates = [];
  const published = await request(TYPES.publishTrack, TYPES.trackPublished, {
    kind: "audio",
    source: "microphone",
    payload_type: 111,
  });
  await prepareAudio(microphone);
  await openVoiceSocket(`${wsOrigin}/rtc/v1/voice?token=${encodeURIComponent(token)}`);
  setStatus(`WebRTC room connected · Sarvam voice agent ready · ${peer.connectionState}`);
  peer.onconnectionstatechange = () => {
    setStatus(`WebRTC ${peer.connectionState} · Sarvam voice agent active`);
  };
  appendTranscript("System", `Microphone published as ${published.track_sid}. Sarvam will greet you shortly.`);
  leaveButton.disabled = false;
  subscribeButton.disabled = false;
}

async function subscribe() {
  const trackSid = document.querySelector("#track-sid").value.trim();
  if (!trackSid) throw new Error("Enter the remote audio track SID");
  await request(TYPES.subscribeTrack, TYPES.trackSubscribed, { track_sid: trackSid });
  setStatus(`Subscribed to ${trackSid}.`);
}

async function disconnect() {
  endCallScheduled = false;
  stopPlayback();
  voiceSocket?.close(1000, "User left");
  try {
    if (socket?.readyState === WebSocket.OPEN) await request(TYPES.leaveRoom, TYPES.leaveRoom, {});
  } catch (_) {
    // Closing the WebSocket also tears down the server-side participant.
  }
  peer?.close();
  micSource?.disconnect();
  captureNode?.disconnect();
  mutedOutput?.disconnect();
  microphone?.getTracks().forEach((track) => track.stop());
  socket?.close();
  if (audioContext && audioContext.state !== "closed") await audioContext.close();
  peer = microphone = socket = voiceSocket = audioContext = micSource = captureNode = mutedOutput = null;
  remoteAudio.srcObject = null;
  joinButton.disabled = false;
  leaveButton.disabled = true;
  subscribeButton.disabled = true;
  localCandidates = [];
  remoteCandidates = [];
  setStatus("Disconnected");
}

joinButton.addEventListener("click", () => {
  connect().catch(async (error) => {
    await disconnect();
    setStatus(`Could not join: ${error.message}`);
  });
});
leaveButton.addEventListener("click", disconnect);
getTokenButton.addEventListener("click", () => {
  fetchDemoToken().catch((error) => setStatus(`Could not get token: ${error.message}`));
});
subscribeButton.addEventListener("click", () => {
  subscribe().catch((error) => setStatus(`Could not subscribe: ${error.message}`));
});
