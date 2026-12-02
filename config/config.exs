import Config

config :e_voice_kit,
  port: 4000,
  brain_bridge_url: "ws://localhost:3000/voice-bridge",
  brain_agent_url: nil,
  brain_agent_api_key: nil,
  brain_agent_headers: %{},
  brain_agent_query_params: %{},
  default_stt_provider: :deepgram,
  default_tts_provider: :cartesia

# D6 queue bounds (messages per queue). Every bounded queue has a name, a
# configured maximum, a drop policy, and a `[:queue, :drop]` telemetry counter;
# see EVoiceKit.Pipeline.BoundedQueue.
config :e_voice_kit, :queue_bounds,
  default: 200,
  stt_client: 200,
  tts_client: 200,
  egress_audio: 200

# D2: bounded pre-auth window — a connected signaling socket must send
# client_hello within this deadline or the connection is closed (WS close
# code 4400). Set to :infinity to disable (not recommended in production).
config :e_voice_kit, :hello_deadline_ms, 10_000

# D5: reconnect window — how long a room holds the membership, tracks and
# subscriptions of a participant whose socket dropped without a goodbye.
# A resume with a valid token inside the window reattaches; expiry runs the
# full teardown. Set to :infinity to disable expiry (not recommended).
config :e_voice_kit, :reconnect_window_ms, 30_000

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :call_id]

import_config "#{config_env()}.exs"
