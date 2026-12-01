# @e-voice-kit/client

Browser SDK for connecting a web application to an E-Voice-Kit deployment. The modules are ESM TypeScript packages with generated type declarations:

- `@e-voice-kit/client`: framework-independent browser client and protocol codec.
- `@e-voice-kit/react`: React hook.
- `@e-voice-kit/vue`: Vue composable.
- `@e-voice-kit/agent`: Node.js helper for hosting an HTTP/SSE endpoint called by E-Voice-Kit's server-side HTTP agent bridge.

## Install

```sh
npm install @e-voice-kit/client
```

## Connect from a browser application

Have your application backend request a short-lived room token using its trusted issuer credentials. Return only the participant token to the browser; never ship `EVK_TOKEN_ISSUER_KEY` or `EVK_AUTH_SECRET` to frontend code.

```js
import { EVoiceKitClient } from "@e-voice-kit/client";

const client = new EVoiceKitClient({
  endpoint: "https://voice.example.com/rtc/v1",
  tokenProvider: async ({ room, identity }) => {
    const response = await fetch("/api/voice-token", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ room, identity })
    });
    if (!response.ok) throw new Error("Could not get a voice token");
    return response.json(); // { token: "..." }
  }
});

client.on("track", ({ track, streams }) => {
  const audio = document.querySelector("#remote-audio");
  audio.srcObject = streams[0] ?? new MediaStream([track]);
  audio.play().catch(() => {}); // The browser may require a user gesture.
});

await client.connect({ room: "support", identity: "user-123" });
await client.publishMicrophone();
// Later: await client.leave();
```

The backend token endpoint accepts `tenant_id`, `room`, `identity`, `permissions`, and optionally `ttl` (up to one hour). It authenticates the server request with the `x-evk-issuer-key` header. Your application backend should proxy this operation; the SDK does not call the issuer endpoint directly.

## React

```jsx
import { useEVoiceKit } from "@e-voice-kit/react";

function VoiceRoom() {
  const voice = useEVoiceKit({ endpoint: "https://voice.example.com/rtc/v1", tokenProvider });
  return <button disabled={voice.state === "connecting"} onClick={() => voice.connect({ room: "support", identity: "user-123" })}>
    {voice.state === "connected" ? "Connected" : "Join voice"}
  </button>;
}
```

## Vue

```vue
<script setup>
import { useEVoiceKit } from "@e-voice-kit/vue";
const voice = useEVoiceKit({ endpoint: "https://voice.example.com/rtc/v1", tokenProvider });
</script>
<template>
  <button :disabled="voice.state.value === 'connecting'" @click="voice.connect({ room: 'support', identity: 'user-123' })">
    {{ voice.state.value === 'connected' ? 'Connected' : 'Join voice' }}
  </button>
</template>
```

## API and current server support

- `connect({ room, identity, token? })` obtains or accepts a participant token, negotiates the EVK1 handshake, and joins the room. The `connected` event receives the server's join response, including participant ID and permissions.
- `publishMicrophone({ constraints? })` captures a microphone, negotiates SDP/ICE, and awaits the published-track response. `publishTrack()` exposes the signaling operation directly.
- `subscribeTrack(trackSid)` requests the server's supported remote audio subscription. Remote media arrives through the `track` event.
- `ping(timestamp?)` sends a ping and resolves with the server's pong response.
- `leave()` waits for the room leave response, then closes local media and signaling; `disconnect()` closes locally.
- `on(event, listener)` returns an unsubscribe function. Every inbound protocol frame emits `message`; named server events include `serverHello`, `serverReady`, `joined`, `left`, `participantJoined`, `participantLeft`, `sdpAnswer`, `iceCandidate`, `trackPublished`, `trackSubscribed`, `dataPacket`, `pong`, and `error`. Unknown numeric messages emit `unknownMessage`. Participant-presence and data-packet events are available for forward compatibility but are not emitted/handled by the current server implementation.
- `SERVER_CAPABILITIES` identifies which features currently have server handlers. Active handlers support handshake, join/leave, ping, SDP offer/answer, trickle ICE, track publication, and one audio track subscription per peer. Protocol numbers for unpublish, unsubscribe, data packets, participant presence, and video exist, but the server does not currently implement those operations. The SDK does not claim support for them.
- The SDK sends uncompressed EVK1 frames. Video, DataChannels, reconnection, compression codecs beyond `none`, and browser wrappers for telephony/webhook administration are not implemented in the current server client path.
- WebRTC and microphone capture require a browser with `RTCPeerConnection`, `getUserMedia`, and a secure context (HTTPS or localhost). The package can be imported by Node.js projects for shared types/protocol tooling, but media capture is browser-only.

## Development

This directory is an npm workspace. `core/`, `react/`, `vue/`, and `agent/` build and publish as separate modules. Run `npm run build` to emit JavaScript and `.d.ts` declarations; run `npm test` for protocol, client signaling, and Node agent endpoint tests.
