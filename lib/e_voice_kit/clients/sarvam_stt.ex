defmodule EVoiceKit.Clients.SarvamSTT do
  @moduledoc "Realtime Saaras speech recognition over Sarvam's WebSocket API."
  @behaviour EVoiceKit.Providers.STT
  use WebSockex
  require Logger

  alias EVoiceKit.Pipeline.BoundedQueue

  @default_host "api.sarvam.ai"
  # Mailbox bound label for D6 telemetry.
  @queue_name "stt.sarvam"
  defstruct session_pid: nil, call_id: nil, language_code: "hi-IN", model: "saaras:v4"

  @impl EVoiceKit.Providers.STT
  def start_link(session_pid, call_id, opts \\ []) do
    api_key = opts[:api_key] || Application.get_env(:e_voice_kit, :sarvam_api_key)

    language =
      opts[:language_code] || Application.get_env(:e_voice_kit, :sarvam_stt_language, "hi-IN")

    model = opts[:model] || Application.get_env(:e_voice_kit, :sarvam_stt_model, "saaras:v4")

    params =
      URI.encode_query(%{
        "model" => model,
        "language_code" => language,
        "stream_type" => "fast",
        "encoding" => "mulaw",
        "sample_rate" => "8000"
      })

    state = %__MODULE__{
      session_pid: session_pid,
      call_id: call_id,
      language_code: language,
      model: model
    }

    WebSockex.start_link(
      "wss://#{@default_host}/speech-to-text-realtime/ws?#{params}",
      __MODULE__,
      state,
      extra_headers: [{"api-subscription-key", api_key || ""}]
    )
  end

  @impl EVoiceKit.Providers.STT
  def send_audio(pid, mulaw) when is_binary(mulaw) do
    case BoundedQueue.admit(pid, @queue_name, :outbound_audio, :stt_client) do
      :ok ->
        WebSockex.send_frame(
          pid,
          {:text, Jason.encode!(%{"event" => "audio_input", "audio" => Base.encode64(mulaw)})}
        )

      error ->
        error
    end
  end

  @impl EVoiceKit.Providers.STT
  def close(pid), do: WebSockex.send_frame(pid, {:text, Jason.encode!(%{"event" => "end"})})

  @impl true
  def handle_connect(_conn, state) do
    Logger.info(
      "[SarvamSTT:#{state.call_id}] Connected (#{state.model}, #{state.language_code}, PCMU/8kHz)"
    )

    {:ok, state}
  end

  @impl true
  def handle_frame({:text, msg}, state) do
    case Jason.decode(msg) do
      {:ok, event} when is_map(event) ->
        handle_event(event, state)

      {:error, reason} ->
        Logger.warning("[SarvamSTT:#{state.call_id}] Invalid event: #{inspect(reason)}")
        {:ok, state}
    end
  end

  def handle_frame(_frame, state), do: {:ok, state}

  defp handle_event(%{"type" => "error"} = event, state) do
    Logger.error("[SarvamSTT:#{state.call_id}] Provider error: #{inspect(event)}")
    {:ok, state}
  end

  defp handle_event(event, state) do
    data = Map.get(event, "data", event)
    event_type = Map.get(event, "event") || Map.get(event, "type")

    text =
      Map.get(data, "text") || Map.get(data, "transcript") ||
        Map.get(event, "text") || Map.get(event, "transcript")

    cond do
      event_type in ["vad.speech_start", "speech_start"] ->
        send(state.session_pid, {:stt_speech_started, state.call_id})

      is_binary(text) and String.trim(text) != "" and
          (event_type in ["transcript.final", "transcript_final"] or
             Map.get(data, "is_final") == true) ->
        send(state.session_pid, {:stt_transcript, state.call_id, String.trim(text), true, true})

      is_binary(text) and String.trim(text) != "" ->
        send(state.session_pid, {:stt_speech_started, state.call_id})

      true ->
        :ok
    end

    {:ok, state}
  end

  @impl true
  def handle_disconnect(%{reason: reason}, state) do
    Logger.info("[SarvamSTT:#{state.call_id}] Disconnected: #{inspect(reason)}")
    {:ok, state}
  end
end
