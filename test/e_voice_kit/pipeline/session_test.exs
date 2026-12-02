defmodule EVoiceKit.Pipeline.SessionTest do
  use ExUnit.Case, async: true
  alias EVoiceKit.Pipeline.{Buffer, Session}

  describe "Call Session buffer & config" do
    test "speaks an optional goodbye before hanging up" do
      state = %Session{
        call_id: "test_call",
        transport_pid: self(),
        tts_handle: self(),
        goodbye_message: "Goodbye, Maya."
      }

      assert {:noreply, ending_state} = Session.handle_info(:brain_end_call, state)
      assert ending_state.end_after_tts?
      assert ending_state.status == :speaking
      assert_receive {:"$websockex_cast", {:stream_text, "Goodbye, Maya.", false}}

      audio = :binary.copy(<<0xFF>>, 160)
      assert {:noreply, audio_state} = Session.handle_info({:tts_audio_chunk, audio}, ending_state)
      assert audio_state.goodbye_audio_bytes == 160
      assert_receive {:send_audio, ^audio}

      assert {:noreply, waiting_state} = Session.handle_info({:tts_turn_completed, "test_call"}, audio_state)
      assert is_binary(waiting_state.goodbye_mark_name)
      assert_receive {:send_mark, mark_name}
      assert mark_name == waiting_state.goodbye_mark_name

      assert {:stop, :normal, ended_state} =
               Session.handle_info({:carrier_mark, mark_name}, waiting_state)

      assert ended_state.status == :ended
      assert_receive :hangup
    end

    test "speaks a fully supplied goodbye string without interpreting its contents" do
      state = %Session{call_id: "test_call", transport_pid: self(), tts_handle: self()}

      assert {:noreply, updated_state} =
               Session.handle_info({:brain_goodbye, "Goodbye, {{user_name}}!"}, state)

      assert updated_state.goodbye_message == "Goodbye, {{user_name}}!"
      assert_receive {:"$websockex_cast", {:stream_text, "Goodbye, {{user_name}}!", false}}
    end

    test "hangs up immediately when the optional goodbye is not configured" do
      state = %Session{call_id: "test_call", transport_pid: self()}

      assert {:stop, :normal, ended_state} = Session.handle_info(:brain_end_call, state)
      assert ended_state.status == :ended
      assert_receive :hangup
    end

    test "Buffer packetizes and flushes audio" do
      buf = Buffer.new(160)
      {packets, buf1} = Buffer.push(buf, :binary.copy(<<0xFF>>, 320))

      assert length(packets) == 2
      assert byte_size(hd(packets)) == 160
      assert Buffer.pending_bytes(buf1) == 0

      # Push remainder and flush
      {_p, buf2} = Buffer.push(buf1, :binary.copy(<<0xFF>>, 50))
      assert Buffer.pending_bytes(buf2) == 50

      flushed = Buffer.flush(buf2)
      assert Buffer.pending_bytes(flushed) == 0
    end

    test "Session handles DTMF, carrier marks, and speech endpointing" do
      state = %Session{
        call_id: "test_call",
        transport_pid: self(),
        status: :speaking
      }

      # 1. DTMF Keypad Tone
      assert {:noreply, updated_state} = Session.handle_info({:caller_dtmf, "5"}, state)
      assert updated_state.status == :thinking

      # 2. Carrier Playback Mark Complete
      assert {:noreply, listening_state} = Session.handle_info({:carrier_mark, "greeting_done"}, state)
      assert listening_state.status == :listening

      # 3. Speech Endpointing Detected
      assert {:noreply, ^state} = Session.handle_info({:stt_speech_ended, "test_call"}, state)

      # 4. Carrier Stream Error
      assert {:noreply, ^state} = Session.handle_info({:carrier_error, "network_glitch"}, state)
    end
  end
end
