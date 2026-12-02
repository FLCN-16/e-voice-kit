defmodule EVoiceKit.WebhookBodyReader do
  @moduledoc """
  `Plug.Parsers` `:body_reader` that caches the raw request body.

  Signature verification must hash the exact bytes the carrier sent, but
  `Plug.Parsers` consumes the body while decoding it. This reader stores every
  chunk as it passes through (`EVoiceKit.Webhooks.Verification.raw_body/1`
  reassembles them). Bodies stay small for webhook traffic, so accumulation
  in process memory is bounded.
  """

  @spec read(Plug.Conn.t(), Plug.Parsers.body_reader_opts()) ::
          {:ok | :more, binary(), Plug.Conn.t()} | {:error, term()}
  def read(conn, opts) do
    case Plug.Conn.read_body(conn, opts) do
      {:ok, body, conn} -> {:ok, body, cache(conn, body)}
      {:more, body, conn} -> {:more, body, cache(conn, body)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp cache(conn, body) do
    update_in(conn.assigns[:raw_body], &[body | &1 || []])
  end
end
