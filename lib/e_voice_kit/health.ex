defmodule EVoiceKit.Health do
  @moduledoc """
  Health and readiness logic backing the `/health` and `/ready` endpoints.

  `/health` is liveness-only: as long as this module's `live?/0` is invoked from a
  running process, the node is up. It must never report down from configuration
  drift, so load balancers do not flap on a bad rollout.

  `/ready` is the gate that may fail a node out of rotation. It reports ready only
  when:

    * the auth secret is configured (≥ 32 bytes) and is not the dev default;
    * the room registry process is responsive to a probe lookup;
    * the configured default STT/TTS pipeline providers have their credentials present.

  """

  @dev_default_secret "evk_default_development_secret_change_in_production"

  # Which application-env key holds the credential for each provider. A provider
  # absent from this map (e.g. self-hosted whisper) needs no credential to be
  # considered configured.
  @provider_key_config %{
    deepgram: :deepgram_api_key,
    assemblyai: :assemblyai_api_key,
    sarvam: :sarvam_api_key,
    cartesia: :cartesia_api_key,
    elevenlabs: :elevenlabs_api_key,
    fishaudio: :fishaudio_api_key,
    openai: :openai_api_key
  }

  @type check_result :: %{optional(String.t()) => boolean()}

  @doc "Liveness: the node is up and executing code. Never consults configuration."
  @spec live?() :: boolean()
  def live?, do: true

  @doc "Returns `{ready?, checks}` where checks maps each readiness probe to its boolean result."
  @spec ready() :: {boolean(), check_result()}
  def ready do
    checks = %{
      "auth_secret" => auth_secret_ready?(),
      "room_registry" => room_registry_ready?(),
      "pipeline_providers" => pipeline_providers_configured?()
    }

    ready = checks |> Map.values() |> Enum.all?()
    {ready, checks}
  end

  @doc """
  The readiness checks as a plain map, for the `/ready` response body.
  """
  @spec ready_checks() :: check_result()
  def ready_checks do
    {_, checks} = ready()
    checks
  end

  @doc "True when the effective auth secret is present, ≥ 32 bytes, and not the dev default."
  @spec auth_secret_ready?() :: boolean()
  def auth_secret_ready? do
    case EVoiceKit.Auth.Token.get_secret() do
      secret when is_binary(secret) ->
        byte_size(secret) >= 32 and secret != @dev_default_secret

      _ ->
        false
    end
  end

  @doc "True when the room registry process is alive and answers a probe lookup."
  @spec room_registry_ready?() :: boolean()
  def room_registry_ready? do
    alive? = GenServer.whereis(EVoiceKit.Rooms.Registry) |> is_pid()

    responsive? =
      try do
        # A lookup for an absent key must return promptly and cleanly.
        EVoiceKit.Rooms.Registry.lookup("__readiness_probe__") == {:error, :not_found}
      rescue
        _ -> false
      catch
        :exit, _ -> false
      end

    alive? and responsive?
  end

  @doc "True when the configured default STT and TTS providers have credentials present."
  @spec pipeline_providers_configured?() :: boolean()
  def pipeline_providers_configured? do
    stt = Application.get_env(:e_voice_kit, :default_stt_provider)
    tts = Application.get_env(:e_voice_kit, :default_tts_provider)

    provider_configured?(stt) and provider_configured?(tts)
  end

  defp provider_configured?(provider) when is_atom(provider) do
    case Map.fetch(@provider_key_config, provider) do
      {:ok, key_env} ->
        case Application.get_env(:e_voice_kit, key_env) do
          key when is_binary(key) -> byte_size(String.trim(key)) > 0
          _ -> false
        end

      # Provider without a credential requirement (e.g. self-hosted whisper).
      :error ->
        true
    end
  end

  defp provider_configured?(_), do: false
end
