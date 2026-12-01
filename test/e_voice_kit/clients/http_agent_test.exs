defmodule EVoiceKit.Clients.HTTPAgentTest do
  use ExUnit.Case, async: true

  alias EVoiceKit.Clients.HTTPAgent

  test "routes current turn events to the voice session and ignores stale turns" do
    state = %HTTPAgent{session_pid: self(), call_id: "call-1", active_turn_id: 2}

    assert {:noreply, ^state} =
             HTTPAgent.handle_info({:http_agent_event, 1, {"token", %{"text" => "stale"}}}, state)

    assert {:noreply, ^state} =
             HTTPAgent.handle_info({:http_agent_event, 2, {"token", %{"text" => "Hello."}}}, state)

    assert_receive {:brain_token, "Hello."}
  end

  test "routes transfer and hangup actions using the pipeline action names" do
    state = %HTTPAgent{session_pid: self(), call_id: "call-1", active_turn_id: 1}

    assert {:noreply, ^state} =
             HTTPAgent.handle_info({:http_agent_event, 1, {"action", %{"action" => "transfer", "payload" => %{"target" => "+15550000000"}}}}, state)

    assert_receive {:brain_action, :transfer, %{"target" => "+15550000000"}}
  end

  test "routes the agent's complete goodbye text without modifying it" do
    state = %HTTPAgent{session_pid: self(), call_id: "call-1", active_turn_id: 1}
    text = "Goodbye, Rishabh!"

    assert {:noreply, ^state} =
             HTTPAgent.handle_info({:http_agent_event, 1, {"goodbye", %{"text" => text}}}, state)

    assert_receive {:brain_goodbye, ^text}
  end

  test "decodes a JSON SSE event with an explicit event name" do
    assert {:ok, "token", %{"text" => "Hello there."}} =
             HTTPAgent.decode_sse_event(~s({"text":"Hello there."}), "token")
  end

  test "event name in the payload overrides the SSE event field" do
    assert {:ok, "turn_complete", %{"event" => "turn_complete"}} =
             HTTPAgent.decode_sse_event(~s({"event":"turn_complete"}), "token")
  end

  test "rejects non-object or malformed event payloads" do
    assert {:error, :event_must_be_a_json_object} = HTTPAgent.decode_sse_event("[]")
    assert {:error, {:invalid_json, _}} = HTTPAgent.decode_sse_event("not-json")
  end
end
