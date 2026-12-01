import { render } from "@solidjs/web";
import { createSignal, onSettled } from "solid-js";
import { useEVoiceKit } from "@e-voice-kit/solid";
import { ArrowUpRight, Check, ChevronRight, CircleX, Headphones, Info, LogOut, Radio, Trash } from "@lucide/solid";
import "./style.css";

async function requestDemoCredential() {
  const response = await fetch("/e-voice-kit/rtc/v1/demo-token", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({})
  });
  const data = await response.json();
  if (!response.ok || !data.token) throw new Error(data.error || `Demo token request failed (${response.status})`);
  return data as { token: string; room: string; identity: string };
}

function App() {
  const [room, setRoom] = createSignal("browser-example");
  const [identity, setIdentity] = createSignal("assigned when you join");
  const [logs, setLogs] = createSignal<{ text: string; tone: string }[]>([]);
  const [remoteStream, setRemoteStream] = createSignal<MediaStream | null>(null);
  const [assistantAudio, setAssistantAudio] = createSignal(false);
  const [rtcState, setRtcState] = createSignal("new");
  const [starting, setStarting] = createSignal(false);
  let audio: HTMLAudioElement | undefined;

  const log = (text: string, tone = "info") => {
    setLogs(current => [...current, { text: `${new Date().toLocaleTimeString()}  ${text}`, tone }]);
  };

  const voice = useEVoiceKit({
    endpoint: `${window.location.origin}/e-voice-kit/rtc/v1`,
    tokenProvider: async () => (await requestDemoCredential()).token
  });

  const off = [
    voice.client.on("error", error => log(error.message || String(error), "error")),
    voice.client.on("connected", payload => log(`Joined ${payload.room} as ${payload.participant_id}`, "success")),
    voice.client.on("track", event => {
      const stream = event.streams[0] ?? new MediaStream([event.track]);
      setRemoteStream(stream);
      setAssistantAudio(true);
      if (audio) {
        audio.srcObject = stream;
        void audio.play().catch(error => log(`Click play to hear the agent: ${error.message}`, "error"));
      }
      log("Agent WebRTC audio track received", "success");
    }),
    voice.client.on("connectionState", value => {
      setRtcState(value);
      log(`WebRTC connection: ${value}`, value === "connected" ? "success" : "info");
    })
  ];

  onSettled(() => () => off.forEach(remove => remove()));

  async function startConversation() {
    if (starting()) return;
    setStarting(true);
    try {
      log("Requesting a short-lived demo token…");
      const credential = await requestDemoCredential();
      setRoom(credential.room);
      setIdentity(credential.identity);
      log(`Connecting to room ${credential.room}…`);
      await voice.connect({ room: credential.room, identity: credential.identity, token: credential.token });
      await voice.publishMicrophone();
      log("Microphone is live over WebRTC. Speak to the Sarvam voice agent.", "success");
    } catch (error) {
      log(error instanceof Error ? error.message : String(error), "error");
      if (voice.state() !== "disconnected") {
        try { await voice.leave(); } catch { /* Keep the original startup error visible. */ }
      }
    } finally {
      setStarting(false);
    }
  }

  async function disconnect() {
    await voice.leave();
    setAssistantAudio(false);
    setRemoteStream(null);
    setRtcState("new");
    if (audio) audio.srcObject = null;
    log("Disconnected");
  }

  return (
    <main class="shell">
      <header class="topbar">
        <a class="brand" href="#"><span class="brand-mark">EV</span> E-VOICE-KIT <span class="brand-divider">/</span> WEB CLIENT</a>
        <span class="framework-badge"><i></i> SOLIDJS 2.0</span>
      </header>

      <section class="intro">
        <div class="eyebrow"><span class="eyebrow-line"></span> REALTIME VOICE SDK</div>
        <h1>Voice, connected.</h1>
        <p class="subtitle">A browser client built with SolidJS 2.0 and the E-Voice-Kit core SDK.</p>
      </section>

      <section class="workspace">
        <div class="panel setup-panel">
          <div class="panel-heading"><div><span class="step">01</span><h2>Voice agent</h2></div><span class="panel-kicker">SARVAM · NATIVE PIPELINE</span></div>
          <label>ROOM NAME<input value={room()} readOnly /></label>
          <label>PARTICIPANT IDENTITY<input value={identity()} readOnly /></label>
          <div class="actions">
            <button class="button primary" disabled={starting() || voice.state() !== "disconnected"} onClick={startConversation}><ArrowUpRight size={15} aria-hidden="true" /> {starting() ? "Starting…" : "Start conversation"}</button>
            <button class="button quiet" disabled={voice.state() === "disconnected" || starting()} onClick={disconnect}><LogOut size={14} aria-hidden="true" /> End call</button>
          </div>
          <div class="session-state"><Radio class={`state-icon ${voice.state()}`} size={14} aria-hidden="true" /><span class="state-label">{voice.state()}</span><span class="state-caption">SIGNALING STATUS</span></div>
        </div>

        <div class="panel media-panel">
          <div class="panel-heading"><div><span class="step">02</span><h2>Audio</h2></div><span class="panel-kicker">LIVE MEDIA</span></div>
          <div class="audio-stage">
            <div class={`audio-orb ${assistantAudio() ? "active" : ""}`}><Headphones class="orb-core" size={25} strokeWidth={1.7} aria-hidden="true" /><span class="orb-ring ring-one"></span><span class="orb-ring ring-two"></span></div>
            <span class="audio-caption">{assistantAudio() ? "AGENT WEBRTC AUDIO" : rtcState() === "connected" ? "WEBRTC MEDIA CONNECTED" : "WAITING FOR WEBRTC MEDIA"}</span>
          </div>
          <audio ref={audio} autoplay aria-label="Agent audio output" class="audio-output" />
          <div class="media-note"><Info size={13} aria-hidden="true" /> Speak naturally. Audio uses WebRTC; the server runs Sarvam STT, LLM, and TTS.</div>
        </div>

        <div class="panel logs-panel">
          <div class="panel-heading"><div><span class="step">03</span><h2>Event stream</h2></div><button class="clear-button" onClick={() => setLogs([])}><Trash size={12} aria-hidden="true" /> CLEAR LOG</button></div>
          <div class="logs" role="log" aria-live="polite">
            <For each={logs()}>{entry => <div class={`log-entry ${entry.tone}`}><span class="log-marker">{entry.tone === "error" ? <CircleX size={13} aria-hidden="true" /> : entry.tone === "success" ? <Check size={13} aria-hidden="true" /> : <ChevronRight size={13} aria-hidden="true" />}</span>{entry.text}</div>}</For>
            <Show when={logs().length === 0}><div class="empty-log">Events will appear here when you connect.</div></Show>
          </div>
        </div>
      </section>
      <footer><span>E-VOICE-KIT</span><span>MIC → WEBRTC → SARVAM AGENT → WEBRTC AUDIO</span></footer>
    </main>
  );
}

import { For, Show } from "solid-js";
const root = document.getElementById("root");
if (!root) throw new Error("Missing #root mount element");
render(() => <App />, root);
