defmodule EVoiceKit.Clients.SarvamSTT do
  @moduledoc """
  Streaming WebSocket client for Sarvam AI Saaras Speech-to-Text.

  Specialized for 10+ Indian languages (Hindi, Tamil, Telugu, Kannada, Bengali, etc.).
  Connects to `wss://api.sarvam.ai/speech-to-text-realtime/ws`.
  """

  @behaviour EVoiceKit.Providers.STT
  use WebSockex
  require Logger

  @default_host "api.sarvam.ai"

  defstruct session_pid: nil,
            call_id: nil,
            language_code: "hi-IN",
            model: "saaras:v4"

  @doc """
  Starts a Sarvam AI STT streaming client for an active call.
  """
  @impl EVoiceKit.Providers.STT
  def start_link(session_pid, call_id, opts \\ []) do
    api_key = opts[:api_key] || Application.get_env(:e_voice_kit, :sarvam_api_key)
    language_code = opts[:language_code] || Application.get_env(:e_voice_kit, :sarvam_stt_language, "hi-IN")
    model = opts[:model] || Application.get_env(:e_voice_kit, :sarvam_stt_model, "saaras:v4")

    if is_nil(api_key) or api_key == "" do
      Logger.warning("[SarvamSTT:#{call_id}] SARVAM_API_KEY is not configured")
    end

    params =
      URI.encode_query(%{
        "language_code" => language_code,
        "model" => model,
        "sample_rate" => "8000",
        "encoding" => "mulaw",
        "stream_type" => "fast"
      })

    url = "wss://#{@default_host}/speech-to-text-realtime/ws?#{params}"

    headers = [
      {"api-subscription-key", api_key || ""}
    ]

    state = %__MODULE__{
      session_pid: session_pid,
      call_id: call_id,
      language_code: language_code,
      model: model
    }

    WebSockex.start_link(url, __MODULE__, state, extra_headers: headers)
  end

  @doc """
  Streams 8 kHz μ-law audio to Sarvam AI's realtime API.
  """
  @impl EVoiceKit.Providers.STT
  def send_audio(pid, mulaw_chunk) when is_binary(mulaw_chunk) do
    payload = Jason.encode!(%{event: "audio_input", audio: Base.encode64(mulaw_chunk)})
    WebSockex.send_frame(pid, {:text, payload})
  end

  @doc """
  Closes the streaming STT connection.
  """
  @impl EVoiceKit.Providers.STT
  def close(pid) do
    WebSockex.send_frame(pid, {:text, Jason.encode!(%{event: "flush"})})
  end

  # WebSockex Callbacks

  @impl true
  def handle_connect(_conn, state) do
    Logger.info("[SarvamSTT:#{state.call_id}] Connected to Sarvam STT stream (Lang: #{state.language_code})")
    {:ok, state}
  end

  @impl true
  def handle_frame({:text, msg}, state) do
    case Jason.decode(msg) do
      {:ok, %{"event" => "transcript.final", "text" => text}} ->
        trimmed = String.trim(text)

        if trimmed != "" do
          Logger.info("[SarvamSTT:#{state.call_id}] Final transcript: #{inspect(trimmed)}")
          send(state.session_pid, {:stt_transcript, state.call_id, trimmed, true, true})
        end

        {:ok, state}

      {:ok, %{"event" => "vad.speech_start"}} ->
        send(state.session_pid, {:stt_speech_started, state.call_id})
        {:ok, state}

      {:ok, %{"event" => "transcript.partial", "text" => text}} ->
        send(state.session_pid, {:stt_transcript_partial, state.call_id, text})
        {:ok, state}

      {:ok, %{"event" => "error"} = error} ->
        Logger.warning("[SarvamSTT:#{state.call_id}] Sarvam error: #{inspect(Map.take(error, ["code", "message", "is_fatal"]))}")
        {:ok, state}

      {:ok, _} ->
        {:ok, state}

      {:error, err} ->
        Logger.warning("[SarvamSTT:#{state.call_id}] Failed to decode STT JSON: #{inspect(err)}")
        {:ok, state}
    end
  end

  @impl true
  def handle_frame({:binary, _}, state), do: {:ok, state}

  @impl true
  def handle_disconnect(%{reason: reason}, state) do
    Logger.info("[SarvamSTT:#{state.call_id}] Sarvam STT disconnected: #{inspect(reason)}")
    {:ok, state}
  end
end
