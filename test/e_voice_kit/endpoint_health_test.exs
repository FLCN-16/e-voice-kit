defmodule EVoiceKit.EndpointHealthTest do
  use ExUnit.Case, async: false

  import Plug.Test

  # Sets System/user-visible env and application env, restoring both afterwards.
  # System env wins inside Auth.Token.get_secret/0, so both layers are controlled.
  setup do
    original_system_secret = System.get_env("EVK_AUTH_SECRET")

    app_env_keys = [
      :auth_secret,
      :deepgram_api_key,
      :assemblyai_api_key,
      :sarvam_api_key,
      :cartesia_api_key,
      :elevenlabs_api_key,
      :fishaudio_api_key,
      :openai_api_key,
      :default_stt_provider,
      :default_tts_provider
    ]

    original_app_env = Map.new(app_env_keys, &{&1, Application.get_env(:e_voice_kit, &1)})

    on_exit(fn ->
      restore_system_secret(original_system_secret)

      Enum.each(original_app_env, fn
        {key, nil} -> Application.delete_env(:e_voice_kit, key)
        {key, value} -> Application.put_env(:e_voice_kit, key, value)
      end)
    end)

    %{original_app_env: original_app_env}
  end

  describe "GET /health" do
    test "stays liveness-only: 200 with no config-derived fields" do
      conn = conn(:get, "/health") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 200

      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "healthy"
      assert is_integer(body["active_calls"])
      refute Map.has_key?(body, "checks")
      refute Map.has_key?(body, "ready")
    end

    test "reports healthy even when the auth secret is the dev default" do
      set_auth_secret("evk_default_development_secret_change_in_production")

      conn = conn(:get, "/health") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["status"] == "healthy"
    end
  end

  describe "GET /ready" do
    test "reports not_ready when the auth secret is the dev default" do
      set_auth_secret("evk_default_development_secret_change_in_production")

      conn = conn(:get, "/ready") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 503

      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "not_ready"
      assert body["checks"]["auth_secret"] == false
    end

    test "reports not_ready when no auth secret is configured at all" do
      set_auth_secret(nil)

      conn = conn(:get, "/ready") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 503
      assert Jason.decode!(conn.resp_body)["checks"]["auth_secret"] == false
    end

    test "reports ready with a real secret and configured pipeline providers" do
      set_auth_secret("test-only-e-voice-kit-secret-at-least-32-bytes")

      # Credential the default pipeline providers (defaults resolve to sarvam).
      Enum.each(
        [:deepgram_api_key, :assemblyai_api_key, :sarvam_api_key, :cartesia_api_key,
         :elevenlabs_api_key, :fishaudio_api_key, :openai_api_key],
        &Application.put_env(:e_voice_kit, &1, "test-provider-key")
      )

      conn = conn(:get, "/ready") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 200

      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "ready"
      assert body["checks"]["auth_secret"] == true
      assert body["checks"]["room_registry"] == true
      assert body["checks"]["pipeline_providers"] == true
    end

    test "reports not_ready when the default pipeline providers lack credentials" do
      set_auth_secret("test-only-e-voice-kit-secret-at-least-32-bytes")

      conn = conn(:get, "/ready") |> EVoiceKit.Endpoint.call([])

      assert conn.status == 503
      assert Jason.decode!(conn.resp_body)["checks"]["pipeline_providers"] == false
    end
  end

  defp set_auth_secret(nil) do
    System.delete_env("EVK_AUTH_SECRET")
    Application.delete_env(:e_voice_kit, :auth_secret)
  end

  defp set_auth_secret(secret) do
    System.put_env("EVK_AUTH_SECRET", secret)
    Application.put_env(:e_voice_kit, :auth_secret, secret)
  end

  defp restore_system_secret(nil), do: System.delete_env("EVK_AUTH_SECRET")
  defp restore_system_secret(secret), do: System.put_env("EVK_AUTH_SECRET", secret)
end
