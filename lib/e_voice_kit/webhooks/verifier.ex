defmodule EVoiceKit.Webhooks.Verifier do
  @moduledoc """
  Behaviour for carrier webhook signature verification plugs (D3).

  Implementations verify one provider's documented signature scheme against
  the raw request body and its configured secret/key, and are fail-closed:
  an unconfigured secret rejects the request.
  """

  @doc "Provider identifier carried in `[:webhook, :rejected]` telemetry metadata."
  @callback provider() :: atom()

  @doc """
  Verify a webhook request. Returns `:ok` or `{:error, reason}` where reason is
  one of `:not_configured`, `:missing_signature`, `:invalid_signature`,
  `:stale_timestamp`, `:invalid_timestamp`, `:token_expired`,
  `:payload_hash_mismatch` or `:malformed_token`.
  """
  @callback verify(Plug.Conn.t(), raw_body :: binary()) :: :ok | {:error, atom()}
end
