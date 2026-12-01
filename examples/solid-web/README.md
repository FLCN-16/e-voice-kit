# SolidJS 2.0 browser example

This Vite app demonstrates a complete native Sarvam voice-agent call in a SolidJS 2.0 interface. The Vite aliases point the SDK and its `@e-voice-kit/client` dependency at their package sources in this repository. It is configured for the public path `https://projects.thefalcon.dev/e-voice-kit/solid/` and uses the E-Voice-Kit server under `/e-voice-kit/` for token issuance and signaling.

## Run

```sh
npm install
npm run dev
```

Before opening the page, configure the Elixir server with `SARVAM_API_KEY` and the Sarvam defaults (`DEFAULT_STT_PROVIDER=sarvam`, `DEFAULT_LLM_PROVIDER=sarvam`, `DEFAULT_TTS_PROVIDER=sarvam`). The demo token endpoint must also be enabled on the host. Open `https://projects.thefalcon.dev/e-voice-kit/solid/`, click **Start conversation**, grant microphone access, and speak. The button requests a short-lived credential, joins the room, and publishes the microphone. Elixir runs Sarvam STT, LLM, and TTS; it sends the greeting and agent response back to the browser as WebRTC audio. Audio/video media use WebRTC, while the WebSocket carries signaling and events only. Use HTTPS or localhost for microphone access.

The app connects to `/e-voice-kit/rtc/v1`, plays the agent's WebRTC audio track, and displays signaling and media events. It does not put Sarvam or token-issuer credentials in the browser.
