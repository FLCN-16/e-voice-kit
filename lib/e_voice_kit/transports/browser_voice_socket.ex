defmodule EVoiceKit.Transports.BrowserVoiceSocket do
  @moduledoc """
  Browser voice-agent WebSocket carrying 8 kHz PCMU audio frames and synthesized
  audio back to the page. A signed room token is required at connection time.
  """

  @behaviour WebSock
  require Logger

  alias EVoiceKit.Auth.Token
  alias EVoiceKit.VoiceAI.BrowserSession

  @max_audio_frame_bytes 1_600

  @impl true
  def init(opts) do
    session =
      case Token.verify(Keyword.get(opts, :token)) do
        {:ok, claims} when is_map(claims) ->
          if can_publish?(claims), do: {:claims, claims}, else: :unauthorized

        {:error, reason} ->
          Logger.warning("Browser voice WebSocket rejected: #{inspect(reason)}")
          :unauthorized
      end

    send(self(), :start_voice_session)
    {:ok, %{session: session, session_pid: nil}}
  end

  @impl true
  def handle_info(:start_voice_session, %{session: {:claims, claims}} = state) do
    case BrowserSession.start_link(claims: claims, transport_pid: self()) do
      {:ok, session_pid} -> {:ok, %{state | session_pid: session_pid}}
      {:error, reason} ->
        Logger.warning("Browser voice provider startup failed: #{inspect(reason)}")
        send_provider_error_and_close(state)
    end
  end

  def handle_info(:start_voice_session, state), do: send_provider_error_and_close(state)

  def handle_info(:close_after_provider_error, state), do: {:stop, :normal, state}

  @impl true
  def handle_in({binary_frame, opcode: :binary}, %{session_pid: pid} = state)
      when is_pid(pid) and is_binary(binary_frame) and byte_size(binary_frame) in 1..@max_audio_frame_bytes do
    send(pid, {:browser_audio, binary_frame})
    {:ok, state}
  end

  def handle_in({_frame, opcode: :binary}, %{session_pid: nil} = state), do: {:ok, state}

  def handle_in({_oversized_frame, opcode: :binary}, state) do
    {:stop, :audio_frame_too_large, state}
  end

  def handle_in({text_frame, opcode: :text}, state) do
    case Jason.decode(text_frame) do
      {:ok, %{"type" => "stop"}} -> {:stop, :normal, state}
      {:ok, %{"type" => "ping"}} ->
        {:push, {:text, Jason.encode!(%{"type" => "pong"})}, state}

      {:ok, _message} -> {:ok, state}
      {:error, _reason} -> {:ok, state}
    end
  end

  @impl true
  def handle_info({:voice_audio, audio}, state) when is_binary(audio) do
    {:push, {:binary, audio}, state}
  end

  def handle_info({:voice_event, event}, state) when is_map(event) do
    {:push, {:text, Jason.encode!(event)}, state}
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def terminate(_reason, %{session_pid: pid}) do
    if is_pid(pid) and Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
    :ok
  catch
    :exit, _reason -> :ok
  end

  defp can_publish?(%{"permissions" => %{"can_publish" => true}}), do: true
  defp can_publish?(_claims), do: false

  defp send_provider_error_and_close(state) do
    Process.send_after(self(), :close_after_provider_error, 500)
    {:push, {:text, Jason.encode!(%{"type" => "provider_error"})}, state}
  end
end
