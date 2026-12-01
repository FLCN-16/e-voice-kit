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

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :call_id]

import_config "#{config_env()}.exs"
