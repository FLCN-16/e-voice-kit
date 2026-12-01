defmodule EVoiceKit.Clients.HTTPAgent do
  @moduledoc """
  Per-call HTTP/SSE bridge to an external conversational agent.

  Each completed user turn is POSTed to the configured agent endpoint. The response
  is an SSE stream containing JSON events such as `token`, `filler`, `goodbye`,
  `turn_complete`, `action`, `reconfigure`, or `end_call`. Stopping the active task closes the HTTP
  stream, allowing an agent service to cancel its upstream model generation.
  """

  use GenServer
  require Logger

  @default_timeout 120_000

  defstruct [:session_pid, :call_id, :endpoint, :task, :active_turn_id,
             turn_number: 0, opts: [], ended?: false]

  def start_link(session_pid, call_id, opts \\ []) do
    endpoint =
      Keyword.get(opts, :agent_url) || Keyword.get(opts, :brain_agent_url) ||
        Application.get_env(:e_voice_kit, :brain_agent_url)

    if is_binary(endpoint) and endpoint != "" do
      GenServer.start_link(__MODULE__, {session_pid, call_id, endpoint, opts})
    else
      {:error, :missing_brain_agent_url}
    end
  end

  def send_user_turn(pid, transcript, confidence \\ 1.0) when is_pid(pid) do
    GenServer.cast(pid, {:user_turn, transcript, confidence})
  end

  def send_interrupt(pid) when is_pid(pid), do: GenServer.cast(pid, :interrupt)
  def send_call_ended(pid, reason) when is_pid(pid), do: GenServer.cast(pid, {:call_ended, reason})

  @impl true
  def init({session_pid, call_id, endpoint, opts}) do
    {:ok, %__MODULE__{session_pid: session_pid, call_id: call_id, endpoint: endpoint, opts: opts}}
  end

  @impl true
  def handle_cast({:user_turn, transcript, confidence}, %{ended?: false} = state) do
    state = cancel_active_turn(state)
    turn_id = state.turn_number + 1
    parent = self()

    body = %{
      "event" => "user_turn",
      "channel" => "voice",
      "call_id" => state.call_id,
      "turn_id" => "#{state.call_id}:#{turn_id}",
      "turn_number" => turn_id,
      "transcript" => transcript,
      "confidence" => confidence,
      "timestamp" => System.system_time(:millisecond),
      "tenant_id" => option(state.opts, :tenant_id),
      "assistant_id" => option(state.opts, :assistant_id),
      "metadata" => option(state.opts, :session_metadata) || option(state.opts, :metadata),
      "caller_number" => option(state.opts, :caller_number),
      "dialed_number" => option(state.opts, :dialed_number),
      "context" => option(state.opts, :agent_context)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()

    task = Task.Supervisor.async_nolink(EVoiceKit.TaskSupervisor, fn ->
      stream_turn(state.endpoint, body, state.opts, parent, turn_id)
    end)

    {:noreply, %{state | task: task, active_turn_id: turn_id, turn_number: turn_id}}
  end

  def handle_cast({:user_turn, _transcript, _confidence}, state), do: {:noreply, state}

  def handle_cast(:interrupt, state) do
    {:noreply, cancel_active_turn(state)}
  end

  def handle_cast({:call_ended, _reason}, state) do
    {:stop, :normal, %{cancel_active_turn(state) | ended?: true}}
  end

  @impl true
  def handle_info({:http_agent_event, turn_id, {event, payload}}, %{active_turn_id: turn_id} = state) do
    {:noreply, dispatch_event(state, event, payload)}
  end

  def handle_info({:http_agent_event, _stale_turn_id, _event}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{task: %Task{ref: task_ref}} = state) when ref == task_ref do
    Process.demonitor(ref, [:flush])
    if match?({:error, _}, result), do: report_error(state, elem(result, 1))
    {:noreply, %{state | task: nil, active_turn_id: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: task_ref}} = state)
      when ref == task_ref do
    if reason != :normal and reason != :shutdown, do: report_error(state, reason)
    {:noreply, %{state | task: nil, active_turn_id: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cancel_active_turn(state)
    :ok
  end

  @doc "Parses one SSE data payload into the bridge event shape."
  def decode_sse_event(data, event_name \\ nil) when is_binary(data) do
    case Jason.decode(data) do
      {:ok, payload} when is_map(payload) ->
        event = payload["event"] || event_name
        {:ok, event, payload}

      {:ok, _other} ->
        {:error, :event_must_be_a_json_object}

      {:error, reason} ->
        {:error, {:invalid_json, reason}}
    end
  end

  defp dispatch_event(state, "token", %{"text" => text}) when is_binary(text) and text != "" do
    send(state.session_pid, {:brain_token, text})
    state
  end

  defp dispatch_event(state, "filler", %{"text" => text}) when is_binary(text) do
    send(state.session_pid, {:brain_filler, text})
    state
  end

  defp dispatch_event(state, "greeting", %{"text" => text}) when is_binary(text) do
    send(state.session_pid, {:brain_greeting, text})
    state
  end

  defp dispatch_event(state, "goodbye", %{"text" => text}) when is_binary(text) do
    send(state.session_pid, {:brain_goodbye, text})
    state
  end

  defp dispatch_event(state, "turn_complete", _payload) do
    send(state.session_pid, :brain_turn_complete)
    state
  end

  defp dispatch_event(state, "action", payload) do
    action =
      case payload["action"] || payload["name"] do
        "hangup" -> :hangup
        "transfer" -> :transfer
        other -> other
      end
    action_payload = payload["payload"] || Map.drop(payload, ["event", "action", "name"])

    if is_binary(action) or is_atom(action) do
      send(state.session_pid, {:brain_action, action, action_payload})
    end

    state
  end

  defp dispatch_event(state, "reconfigure", payload) do
    send(state.session_pid, {:brain_reconfigure, Map.delete(payload, "event")})
    state
  end

  defp dispatch_event(state, "end_call", _payload) do
    send(state.session_pid, :brain_end_call)
    state
  end

  defp dispatch_event(state, "error", payload) do
    report_error(state, payload["message"] || payload["error"] || "agent returned an error event")
    %{state | active_turn_id: nil}
  end

  defp dispatch_event(state, event, _payload) do
    Logger.debug("[HTTPAgent:#{state.call_id}] Ignoring unsupported SSE event #{inspect(event)}")
    state
  end

  defp stream_turn(endpoint, body, opts, parent, turn_id) do
    headers = request_headers(opts)
    url = request_url(endpoint, opts)
    request = Finch.build(:post, url, headers, Jason.encode!(body))
    initial = %{status: nil, buffer: "", event: nil, data: [], parent: parent, turn_id: turn_id, error: nil}
    timeout = Keyword.get(opts, :agent_timeout, Application.get_env(:e_voice_kit, :brain_agent_timeout, @default_timeout))

    case Finch.stream(request, EVoiceKit.Finch, initial, &handle_stream_event/2,
           receive_timeout: timeout) do
      {:ok, %{status: status} = result} when status in 200..299 ->
        result = flush_sse(result)
        if result.error, do: {:error, result.error}, else: send_turn_complete(result)

      {:ok, %{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  defp handle_stream_event({:status, status}, acc), do: %{acc | status: status}
  defp handle_stream_event({:headers, _headers}, acc), do: acc

  defp handle_stream_event({:data, chunk}, acc) do
    {lines, [tail]} = String.split(acc.buffer <> chunk, "\n") |> Enum.split(-1)
    acc = %{acc | buffer: tail}
    Enum.reduce(lines, acc, fn line, state -> consume_sse_line(String.trim_trailing(line, "\r"), state) end)
  end

  defp consume_sse_line("", acc), do: dispatch_sse_frame(acc)
  defp consume_sse_line(":" <> _comment, acc), do: acc
  defp consume_sse_line("event:" <> value, acc), do: %{acc | event: String.trim(value)}
  defp consume_sse_line("data:" <> value, acc), do: %{acc | data: acc.data ++ [String.trim_leading(value)]}
  defp consume_sse_line(_other, acc), do: acc

  defp dispatch_sse_frame(%{data: []} = acc), do: %{acc | event: nil}

  defp dispatch_sse_frame(acc) do
    data = Enum.join(acc.data, "\n")

    case decode_sse_event(data, acc.event) do
      {:ok, event, payload} when is_binary(event) -> send(acc.parent, {:http_agent_event, acc.turn_id, {event, payload}})
      {:ok, nil, _payload} -> Logger.warning("[HTTPAgent] Ignoring SSE event without an event name")
      {:error, reason} -> Logger.warning("[HTTPAgent] Ignoring invalid SSE event: #{inspect(reason)}")
    end

    %{acc | event: nil, data: []}
  end

  defp flush_sse(acc) do
    acc = if acc.buffer != "", do: consume_sse_line(String.trim_trailing(acc.buffer, "\r"), %{acc | buffer: ""}), else: acc
    dispatch_sse_frame(acc)
  end

  defp send_turn_complete(acc) do
    send(acc.parent, {:http_agent_event, acc.turn_id, {"turn_complete", %{}}})
    :ok
  end

  defp request_headers(opts) do
    headers = [{"accept", "text/event-stream"}, {"content-type", "application/json"}]
    api_key = Keyword.get(opts, :agent_api_key) || Application.get_env(:e_voice_kit, :brain_agent_api_key)
    headers = if is_binary(api_key) and api_key != "", do: headers ++ [{"authorization", "Bearer #{api_key}"}], else: headers
    custom_headers = Keyword.get(opts, :agent_headers) || Application.get_env(:e_voice_kit, :brain_agent_headers, [])

    Enum.reduce(normalize_headers(custom_headers), headers, fn {name, value}, acc ->
      normalized_name = String.downcase(name)
      Enum.reject(acc, fn {existing, _} -> String.downcase(existing) == normalized_name end) ++ [{normalized_name, value}]
    end)
  end

  defp request_url(endpoint, opts) do
    params = Keyword.get(opts, :agent_query_params) || Application.get_env(:e_voice_kit, :brain_agent_query_params, %{})
    uri = URI.parse(endpoint)
    existing = URI.decode_query(uri.query || "")
    merged = Map.merge(existing, normalize_query_params(params))
    URI.to_string(%{uri | query: if(map_size(merged) == 0, do: nil, else: URI.encode_query(merged))})
  end

  defp normalize_headers(headers) when is_map(headers), do: Enum.to_list(headers)
  defp normalize_headers(headers) when is_list(headers), do: headers
  defp normalize_headers(_), do: []

  defp normalize_query_params(params) when is_map(params), do: normalize_query_params(Map.to_list(params))

  defp normalize_query_params(params) when is_list(params) do
    Enum.reduce(params, %{}, fn
      {key, value}, acc when is_binary(key) or is_atom(key) ->
        if is_nil(value) do
          acc
        else
          Map.put(acc, to_string(key), query_value(value))
        end

      _, acc ->
        acc
    end)
  end

  defp normalize_query_params(_), do: %{}

  defp query_value(value) when is_binary(value), do: value
  defp query_value(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp query_value(value), do: Jason.encode!(value)

  defp cancel_active_turn(%{task: %Task{} = task} = state) do
    Task.shutdown(task, :brutal_kill)
    %{state | task: nil, active_turn_id: nil}
  end

  defp cancel_active_turn(state), do: %{state | active_turn_id: nil}

  defp report_error(state, reason) do
    Logger.warning("[HTTPAgent:#{state.call_id}] Agent request failed: #{inspect(reason)}")
    send(state.session_pid, {:brain_agent_error, reason})
  end

  defp option(opts, key) do
    Keyword.get(opts, key) ||
      Enum.find_value(opts, fn {option_key, value} ->
        if option_key == Atom.to_string(key), do: value
      end)
  end
end
