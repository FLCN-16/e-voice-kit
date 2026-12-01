# SolidJS 2.0 browser example

This Vite app demonstrates the `@e-voice-kit/solid` SDK in a SolidJS 2.0 interface. The Vite aliases point the SDK and its `@e-voice-kit/client` dependency at their package sources in this repository. It is configured for the public path `https://projects.thefalcon.dev/e-voice-kit/solid/` and uses the E-Voice-Kit server under `/e-voice-kit/` for token issuance and signaling.

## Run

```sh
npm install
npm run dev
```

Open `https://projects.thefalcon.dev/e-voice-kit/solid/`. It requests a short-lived credential from the host's rate-limited demo token endpoint, uses `/e-voice-kit/rtc/v1` for room signaling/events, and carries media over WebRTC. Audio and video tracks are transmitted as WebRTC media; Elixir forwards audio to Sarvam STT and does not send video into transcription. Sarvam's native LLM and TTS run in the Elixir pipeline. Use HTTPS or localhost for microphone access.

The app connects to the current origin at `/rtc/v1` for room events, publishes its microphone over WebRTC, plays the agent's WebRTC audio track, and displays signaling and media events. It does not put issuer credentials in the browser.
