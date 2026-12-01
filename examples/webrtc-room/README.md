# Browser WebRTC room client

This browser example connects to E-Voice-Kit's native WebRTC signaling socket, joins a room, publishes the microphone, and trickles ICE candidates. A second authenticated voice WebSocket carries 20 ms, 8 kHz PCMU frames to Saaras STT and returns Bulbul TTS audio for browser playback. The native Sarvam LLM streams each response into Bulbul. Room signaling uses the project's 28-byte `EVK1` envelope with uncompressed JSON payloads.

## Start the server

From the repository root, configure the server signing secret and token issuer key (both should be at least 32 characters), then start E-Voice-Kit:

```bash
export EVK_AUTH_SECRET='replace-with-a-long-random-signing-secret'
export EVK_TOKEN_ISSUER_KEY='replace-with-a-different-long-random-issuer-key'
mix deps.get
mix run --no-halt
```

When served at `https://projects.thefalcon.dev/e-voice-kit/example/`, the page's **Get demo token** button requests a limited demo token from the server; **Connect voice agent** also fetches one automatically if the token field is empty. The demo endpoint only issues five-minute tokens for the fixed `public-demo/browser-example` room, disables data-channel publishing, and the room is capped at four peers. Nginx rate-limits token requests. This public demo credential is only for the example room.

The deployed `.env` needs `SARVAM_API_KEY`; the language settings default to Hindi, the supported `simran` voice, and Sarvam 105B. The browser requests access through its short-lived token and never receives the provider key.

The browser agent prompt is set in `BrowserSession.browser_agent_system_prompt/0` and can be overridden with `BROWSER_AGENT_SYSTEM_PROMPT`. It asks the agent to answer briefly in the caller's language and, on a clear goodbye, speak a short farewell then call `end_call`. The browser waits for queued farewell audio to finish before leaving the room and closing its WebRTC and voice sockets.

For private rooms, issue a participant token from a trusted shell or backend with the protected issuer endpoint below. Never put the issuer key in browser code:

```bash
curl -sS http://localhost:4000/rtc/v1/token \
  -H "Content-Type: application/json" \
  -H "x-evk-issuer-key: $EVK_TOKEN_ISSUER_KEY" \
  -d '{"tenant_id":"demo","room":"lobby","identity":"browser-user-1","permissions":{"can_publish":true,"can_subscribe":true,"can_publish_data":false},"ttl":900}'
```

Copy the returned `token` into the page when joining a private room. Serve the example from localhost (required by browser microphone permissions):

```bash
cd examples/webrtc-room
python3 -m http.server 8080
```

Open `http://localhost:8080`, keep the server origin as `https://projects.thefalcon.dev/e-voice-kit` for the deployed instance (or change it to `http://localhost:4000` when running the app locally), then click **Get demo token** or **Join and publish microphone**. The server address must be reachable by the browser, and deployments need HTTPS/WSS plus appropriate ICE/TURN configuration for clients behind restrictive NATs.

## Current scope

The native WebRTC/SFU path in this repository is prototype level and browser interoperability is not yet certified. The Sarvam voice agent uses the separate PCMU WebSocket because the existing browser SFU path forwards Opus RTP without decoding it into the 8 kHz audio expected by the Sarvam telephony adapters. The client demonstrates the room connection and a complete speech-to-speech agent turn; room track discovery and general browser interoperability remain prototype limitations.
