defmodule EVoiceKit.Clients.SarvamTTS do
  @moduledoc "Realtime Bulbul speech synthesis over Sarvam's WebSocket API."
  @behaviour EVoiceKit.Providers.TTS
  use WebSockex
  require Logger

  alias EVoiceKit.Pipeline.BoundedQueue

  @default_host "api.sarvam.ai"
  # Mailbox bound label for D6 telemetry.
  @queue_name "tts.sarvam"
  defstruct session_pid: nil,
            call_id: nil,
            language_code: "hi-IN",
            speaker: "simran",
            model: "bulbul:v3",
            flush_after_text?: false

  @impl EVoiceKit.Providers.TTS
  def start_link(session_pid, call_id, opts \\ []) do
    api_key = opts[:api_key] || Application.get_env(:e_voice_kit, :sarvam_api_key)

    language =
      opts[:language_code] || Application.get_env(:e_voice_kit, :sarvam_tts_language, "hi-IN")

    speaker = opts[:speaker] || Application.get_env(:e_voice_kit, :sarvam_tts_speaker, "simran")
    model = opts[:model] || Application.get_env(:e_voice_kit, :sarvam_tts_model, "bulbul:v3")
    query = URI.encode_query(%{"model" => model, "send_completion_event" => "true"})

    state = %__MODULE__{
      session_pid: session_pid,
      call_id: call_id,
      language_code: language,
      speaker: speaker,
      model: model
    }

    WebSockex.start_link("wss://#{@default_host}/text-to-speech/ws?#{query}", __MODULE__, state,
      extra_headers: [{"api-subscription-key", api_key || ""}]
    )
  end

  @impl EVoiceKit.Providers.TTS
  def stream_text(pid, text, continue? \\ true) when is_binary(text) do
    case BoundedQueue.admit(pid, @queue_name, :outbound_text, :tts_client) do
      :ok -> WebSockex.cast(pid, {:stream_text, text, continue?})
      error -> error
    end
  end

  @impl EVoiceKit.Providers.TTS
  def abort(pid), do: WebSockex.cast(pid, :abort_generation)

  @impl true
  def handle_connect(_conn, state) do
    Logger.info(
      "[SarvamTTS:#{state.call_id}] Connected (#{state.model}, #{state.language_code}, #{state.speaker})"
    )

    send(self(), :send_config)
    Process.send_after(self(), :keepalive, 30_000)
    {:ok, state}
  end

  @impl true
  def handle_cast({:stream_text, text, continue?}, state) do
    flush = {:text, Jason.encode!(%{"type" => "flush"})}

    if text == "" and not continue? do
      {:reply, flush, state}
    else
      payload = %{"type" => "text", "data" => %{"text" => text}}
      if not continue?, do: send(self(), :flush_text)
      {:reply, {:text, Jason.encode!(payload)}, state}
    end
  end

  def handle_cast(:abort_generation, state) do
    {:reply, {:text, Jason.encode!(%{"type" => "flush"})}, state}
  end

  @impl true
  def handle_info(:send_config, state) do
    config = %{
      "type" => "config",
      "data" => %{
        "language_code" => state.language_code,
        "speaker" => state.speaker,
        "speech_sample_rate" => 8000,
        "output_audio_codec" => "mulaw"
      }
    }

    {:reply, {:text, Jason.encode!(config)}, state}
  end

  def handle_info(:flush_text, state),
    do: {:reply, {:text, Jason.encode!(%{"type" => "flush"})}, state}

  def handle_info(:keepalive, state) do
    Process.send_after(self(), :keepalive, 30_000)
    {:reply, {:text, Jason.encode!(%{"type" => "ping"})}, state}
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def handle_frame({:text, msg}, state) do
    case Jason.decode(msg) do
      {:ok, %{"type" => "audio", "data" => %{"audio" => audio}}} when is_binary(audio) ->
        send_audio(audio, state)

      {:ok, %{"type" => "audio", "audio" => audio}} when is_binary(audio) ->
        send_audio(audio, state)

      {:ok, %{"type" => type}} when type in ["completion", "complete", "flush"] ->
        send(state.session_pid, {:tts_turn_completed, state.call_id})
        {:ok, state}

      {:ok, %{"type" => "event", "data" => %{"event_type" => "final"}}} ->
        send(state.session_pid, {:tts_turn_completed, state.call_id})
        {:ok, state}

      {:ok, %{"type" => "error"} = event} ->
        Logger.error("[SarvamTTS:#{state.call_id}] Provider error: #{inspect(event)}")
        {:ok, state}

      {:ok, %{"is_final" => true}} ->
        send(state.session_pid, {:tts_turn_completed, state.call_id})
        {:ok, state}

      _ ->
        {:ok, state}
    end
  end

  def handle_frame(_frame, state), do: {:ok, state}

  defp send_audio(base64_audio, state) do
    case Base.decode64(base64_audio) do
      {:ok, mulaw} ->
        send(state.session_pid, {:tts_audio_chunk, mulaw})
        {:ok, state}

      :error ->
        Logger.warning("[SarvamTTS:#{state.call_id}] Ignoring invalid base64 audio frame")
        {:ok, state}
    end
  end

  @impl true
  def handle_disconnect(%{reason: reason}, state) do
    Logger.info("[SarvamTTS:#{state.call_id}] Disconnected: #{inspect(reason)}")
    {:ok, state}
  end
end
