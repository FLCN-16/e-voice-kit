defmodule EVoiceKit.VoiceAI.BrowserSession do
  @moduledoc """
  Realtime voice session for the browser example.

  The browser sends 8 kHz PCMU frames over its voice WebSocket. The existing
  Sarvam adapters decode those frames for Saaras STT and return Bulbul speech
  as PCMU, which the browser plays through Web Audio. The native Sarvam LLM
  provider streams replies into the same TTS connection.
  """

  use GenServer
  require Logger

  alias EVoiceKit.Clients.{STTStreamer, TTSStreamer}
  alias EVoiceKit.LLM.Agent, as: LLMAgent

  defstruct [
    :transport_pid,
    :call_id,
    :stt_handle,
    :tts_handle,
    :agent_pid,
    :tts_language,
    speaking: false,
    hangup_requested: false,
    ending_audio_flushed: false,
    reply_text_started: false,
    end_call_notified: false
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    claims = Keyword.fetch!(opts, :claims)
    call_id = claims["identity"] || "browser-guest"
    transport_pid = Keyword.fetch!(opts, :transport_pid)
    stt_language = Application.get_env(:e_voice_kit, :sarvam_stt_language, "hi-IN")
    tts_language = Application.get_env(:e_voice_kit, :sarvam_tts_language, "hi-IN")
    speaker = Application.get_env(:e_voice_kit, :sarvam_tts_speaker, "simran")
    stt_model = Application.get_env(:e_voice_kit, :sarvam_stt_model, "saaras:v4")
    tts_model = Application.get_env(:e_voice_kit, :sarvam_tts_model, "bulbul:v3")

    with {:ok, stt_handle} <-
           STTStreamer.start_link(self(), call_id,
             stt_provider: :sarvam,
             language_code: stt_language,
             model: stt_model
           ),
         {:ok, tts_handle} <-
           TTSStreamer.start_link(self(), call_id,
             tts_provider: :sarvam,
             language_code: tts_language,
             speaker: speaker,
             model: tts_model
           ),
         {:ok, agent_pid} <-
           LLMAgent.start_link(self(), call_id,
             llm_provider: :sarvam,
             llm_model: Application.get_env(:e_voice_kit, :sarvam_llm_model, "sarvam-105b"),
             system_prompt: browser_agent_system_prompt(),
             tools: end_call_tool(),
             enable_fillers: false
           ) do
      state = %__MODULE__{
        transport_pid: transport_pid,
        call_id: call_id,
        stt_handle: stt_handle,
        tts_handle: tts_handle,
        agent_pid: agent_pid,
        tts_language: tts_language
      }

      send(transport_pid, {:voice_event, %{type: "agent_ready", language: stt_language, speaker: speaker}})
      send(self(), :speak_greeting)
      {:ok, state}
    else
      {:error, reason} ->
        Logger.error("[BrowserVoice:#{call_id}] Provider startup failed: #{inspect(reason)}")
        {:stop, {:provider_start_failed, reason}}
    end
  end

  @impl true
  def handle_info(:speak_greeting, state) do
    TTSStreamer.stream_text(state.tts_handle, "नमस्ते! बताइए, मैं आपकी क्या मदद कर सकता हूँ?", false)
    {:noreply, %{state | speaking: true}}
  end

  def handle_info({:browser_audio, mulaw_frame}, state) when is_binary(mulaw_frame) do
    _ = STTStreamer.send_audio(state.stt_handle, mulaw_frame)
    {:noreply, state}
  end

  def handle_info({:stt_speech_started, _call_id}, state) do
    if state.speaking do
      TTSStreamer.abort(state.tts_handle)
      LLMAgent.abort(state.agent_pid)
      send(state.transport_pid, {:voice_event, %{type: "barge_in"}})
    else
      send(state.transport_pid, {:voice_event, %{type: "speech_started"}})
    end

    {:noreply, %{state | speaking: false}}
  end

  def handle_info({:stt_transcript, _call_id, transcript, _is_final, speech_final}, state) do
    if speech_final do
      send(state.transport_pid, {:voice_event, %{type: "transcript", text: transcript}})
      LLMAgent.user_turn(state.agent_pid, transcript)
      {:noreply, %{state | reply_text_started: false}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:stt_transcript_partial, _call_id, _transcript}, state), do: {:noreply, state}

  def handle_info({:brain_filler, text}, state) do
    TTSStreamer.stream_text(state.tts_handle, text, false)
    {:noreply, %{state | speaking: true}}
  end

  def handle_info({:brain_token, text}, state) do
    TTSStreamer.stream_text(state.tts_handle, text, true)
    {:noreply, %{state | speaking: true, reply_text_started: true}}
  end

  def handle_info(:brain_turn_complete, state) do
    Logger.info("[BrowserVoice:#{state.call_id}] Agent turn complete (hangup=#{state.hangup_requested}, spoke=#{state.reply_text_started})")
    if state.ending_audio_flushed do
      {:noreply, state}
    else
      flush_agent_turn(state)
    end
  end

  defp flush_agent_turn(state) do
    if state.hangup_requested and not state.reply_text_started do
      TTSStreamer.stream_text(state.tts_handle, farewell_for(state.tts_language), false)
      {:noreply, %{state | reply_text_started: true, ending_audio_flushed: true}}
    else
      # Sarvam Bulbul needs an explicit flush after the final LLM sentence chunk.
      TTSStreamer.stream_text(state.tts_handle, "", false)
      {:noreply, %{state | ending_audio_flushed: state.hangup_requested}}
    end
  end

  def handle_info({:brain_action, :hangup, _payload}, state) do
    Logger.info("[BrowserVoice:#{state.call_id}] End-call action received")
    send(state.transport_pid, {:voice_event, %{type: "ending_call"}})
    next_state = %{state | hangup_requested: true}

    if state.reply_text_started do
      TTSStreamer.stream_text(state.tts_handle, "", false)
      {:noreply, %{next_state | ending_audio_flushed: true}}
    else
      TTSStreamer.stream_text(state.tts_handle, farewell_for(state.tts_language), false)
      {:noreply, %{next_state | ending_audio_flushed: true, reply_text_started: true}}
    end
  end

  def handle_info({:tts_audio_chunk, mulaw_audio}, state) do
    send(state.transport_pid, {:voice_audio, mulaw_audio})
    {:noreply, %{state | speaking: true}}
  end

  def handle_info({:tts_turn_completed, _call_id}, state) do
    Logger.info("[BrowserVoice:#{state.call_id}] TTS turn complete (hangup=#{state.hangup_requested}, flushed=#{state.ending_audio_flushed})")
    if state.hangup_requested and state.ending_audio_flushed and not state.end_call_notified do
      send(state.transport_pid, {:voice_event, %{type: "end_call"}})
      {:noreply, %{state | speaking: false, end_call_notified: true}}
    else
      if state.hangup_requested and state.end_call_notified do
        {:noreply, %{state | speaking: false}}
      else
        send(state.transport_pid, {:voice_event, %{type: "audio_complete"}})
        {:noreply, %{state | speaking: false}}
      end
    end
  end

  def handle_info({:EXIT, pid, reason}, state) do
    Logger.warning("[BrowserVoice:#{state.call_id}] Linked process #{inspect(pid)} exited: #{inspect(reason)}")
    send(state.transport_pid, {:voice_event, %{type: "provider_error"}})
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.agent_pid, do: LLMAgent.abort(state.agent_pid)
    if state.stt_handle, do: STTStreamer.close(state.stt_handle)

    case state.tts_handle do
      {_module, pid} when is_pid(pid) -> if Process.alive?(pid), do: Process.exit(pid, :shutdown)
      pid when is_pid(pid) -> if Process.alive?(pid), do: Process.exit(pid, :shutdown)
      _ -> :ok
    end

    :ok
  end

  defp browser_agent_system_prompt do
    System.get_env(
      "BROWSER_AGENT_SYSTEM_PROMPT",
      """
      You are a friendly, helpful voice assistant. Reply in the caller's language using brief, natural spoken sentences.
      If the caller clearly says goodbye or asks to end the conversation, respond with one brief, polite farewell in their language and then call the end_call tool exactly once. The call will close after your farewell has finished playing. Do not end the call for ordinary questions or a casual thank-you.
      """
    )
  end

  defp end_call_tool do
    EVoiceKit.LLM.Tools.default_tools()
    |> Enum.filter(fn tool -> get_in(tool, ["function", "name"]) == "end_call" end)
  end

  defp farewell_for("hi-IN"), do: "अलविदा! फिर बात करेंगे।"
  defp farewell_for(_language), do: "Goodbye! Take care."
end
