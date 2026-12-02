# Contributing to E-Voice-Kit

First off, thank you for considering contributing to E-Voice-Kit! 🎉

E-Voice-Kit is an open-source, ultra-low-latency real-time voice edge built in Elixir on the BEAM. Our mission is to provide the fastest, most reliable, and easiest-to-self-host voice AI platform in the world.

---

## 🛠️ Development Setup

### Prerequisites
* **Elixir 1.15+** and **Erlang/OTP 26+**
* Git

### Local Setup
```bash
# 1. Clone the repository
git clone https://github.com/FLCN-16/e-voice-kit.git
cd e-voice-kit

# 2. Install dependencies
mix deps.get

# 3. Copy sample environment file
cp .env.example .env

# 4. Run the test suite
mix test

# 5. Start interactive console with server
iex -S mix
```

The server will start on `http://localhost:4000`.

---

## 🔌 Authoring a New Pluggable Provider

E-Voice-Kit features a modular, pluggable architecture. Anyone can contribute a new Speech-to-Text (STT), Text-to-Speech (TTS), or Telephony Carrier provider in under 100 lines of Elixir using our base macros and canonical event normalizer.

### Adding an STT Provider
1. Create a module under `lib/e_voice_kit/clients/my_provider_stt.ex`.
2. `use EVoiceKit.Providers.STT, audio_format: :pcm_16` (or `:mulaw` to stream raw G.711 μ-law).
3. Implement the two required hooks, `build_connection/2` and `parse_speech_event/2`:

```elixir
defmodule EVoiceKit.Clients.MyProviderSTT do
  @moduledoc "Streaming WebSocket STT client for MyProvider."

  use EVoiceKit.Providers.STT, audio_format: :mulaw

  require Logger

  defstruct session_pid: nil,
            call_id: nil,
            provider_state: %{}

  @doc """
  Builds the WebSocket connection for a call. The base macro opens the
  socket, routes audio, and normalizes events using what you return here.
  """
  @impl EVoiceKit.Providers.STT
  def build_connection(call_id, opts) do
    api_key = opts[:api_key] || Application.get_env(:e_voice_kit, :my_provider_api_key)

    if is_nil(api_key) or api_key == "" do
      Logger.warning("[STT:#{call_id}] MY_PROVIDER_API_KEY is not configured")
    end

    url = "wss://api.myprovider.com/v1/listen?encoding=mulaw&sample_rate=8000"
    headers = [{"Authorization", "Bearer #{api_key}"}]

    {:ok, url, headers, %{}}
  end

  @doc """
  Parses one raw WebSocket frame into a canonical speech event. Returning a
  bare vendor atom or string (e.g. "vad_started") is automatically normalized
  via `EVoiceKit.Providers.Events`.
  """
  @impl EVoiceKit.Providers.STT
  def parse_speech_event({:text, json_str}, state) do
    case Jason.decode(json_str) do
      {:ok, %{"event" => "vad_started"}} ->
        {:speech_started, state}

      {:ok, %{"event" => "vad_ended"}} ->
        {:speech_ended, state}

      {:ok, %{"event" => "transcript", "text" => text, "final" => is_final}} ->
        {:transcript, text, is_final, is_final, state}

      _ ->
        :ignore
    end
  end

  def parse_speech_event({:binary, _audio}, state), do: :ignore
end
```

4. Optional overrides — the macro supplies defaults you can replace:

```elixir
  # Called when the provider WebSocket connects (e.g. send a session config)
  def handle_connected(state), do: :ok

  # Called on disconnect
  def handle_disconnected(_disconnect_map, state), do: :ok

  # Frame to send when the stream closes (default: :ignore)
  def encode_close_frame(_state), do: :ignore
```

5. Register your provider in `config/config.exs` or dynamically via `config :e_voice_kit, :stt_providers, %{my_provider: EVoiceKit.Clients.MyProviderSTT}`.

The base macro handles the rest: `start_link/3`, audio transcoding (G.711 μ-law ↔ 16-bit PCM), canonical event normalization (`:speech_started`, `:speech_ended`, `:transcript`), and routing messages to the call session. See `lib/e_voice_kit/providers/stt.ex` for the full contract and `lib/e_voice_kit/clients/deepgram_stt.ex` for a complete real-world client.

### Adding a TTS Provider
1. Create a module under `lib/e_voice_kit/clients/my_provider_tts.ex`.
2. `use EVoiceKit.Providers.TTS, audio_format: :mulaw`.
3. Implement `build_connection/2`, `encode_text_frame/3` (turn text into outbound WebSocket frames), and `parse_audio_event/2` (turn inbound frames into `{:audio, bytes, state}` / `{:turn_completed, state}` events). `encode_abort_frame/1` is an optional override for barge-in cancellation.

### Adding a Carrier Transport
1. Create a module under `lib/e_voice_kit/transports/my_carrier_websocket.ex`.
2. `use EVoiceKit.Transports.WebSocketCarrier`.
3. Implement the carrier wire-protocol hooks: `carrier_name/0`, `parse_start_event/2`, `parse_media_event/2`, and `encode_media_frame/2`. Playback controls (`encode_clear_frame/1`, `encode_mark_frame/2`), hangup/transfer encoders, and `init_carrier/1` have overridable defaults — see `lib/e_voice_kit/transports/websocket_carrier.ex` for the full list.

---

## 📐 Code Style & Guidelines

* **Formatting:** Run `mix format` before committing.
* **OTP Idioms:**
  * Keep GenServer callbacks light and non-blocking.
  * Use supervised tasks (`EVoiceKit.TaskSupervisor`) for async operations.
  * Use native binary pattern matching for binary/audio transformations.
* **Documentation:** All public functions should have `@doc` and `@spec` type annotations.

---

## 🚀 Submitting Pull Requests

1. **Fork the repo** and create your branch from `main`:
   ```bash
   git checkout -b feature/my-cool-provider
   ```
2. **Write tests** under `test/` verifying your functionality.
3. Ensure all tests pass:
   ```bash
   mix test
   ```
4. **Commit with clear messages**:
   ```bash
   git commit -m "feat(providers): add Whisper live streaming STT"
   ```
5. **Open a Pull Request** with a description of what was added and how you tested it.

---

## 💬 Community & Help
Have questions or want to discuss architecture?
* Open a [GitHub Discussion](https://github.com/FLCN-16/e-voice-kit/discussions)
* Open an [Issue](https://github.com/FLCN-16/e-voice-kit/issues) for bug reports and feature requests.
