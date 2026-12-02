defmodule EVoiceKit.Telemetry do
  @moduledoc """
  Central telemetry event contract for e-voice-kit (production-hardening D7).

  Every boundary in the control plane emits through this module so handlers can
  rely on one consistent shape: `event` is a list of atoms, `measurements` is a
  map of numeric values, and `metadata` is a map of context.

  Event-name contract — these exact names are emitted by this deliverable and
  by D1 (room lifecycle), D2/D3 (auth + webhook rejections) and D6 (bounded
  queues) as their code lands:

  | Event                      | Emitter               | Measurements                |
  |----------------------------|-----------------------|-----------------------------|
  | `[:room, :started]`        | RoomCoordinator       | `%{count: 1}`               |
  | `[:room, :terminated]`     | RoomCoordinator       | `%{count: 1}`               |
  | `[:participant, :joined]`  | RoomCoordinator       | `%{participants: n}`        |
  | `[:participant, :left]`    | RoomCoordinator       | `%{participants: n}`        |
  | `[:sfu, :packet_dropped]`  | SFU.Router            | `%{count: 1, queue_len: n}` |
  | `[:queue, :drop]`          | bounded queues (D6)   | `%{count: 1}`               |
  | `[:webhook, :rejected]`    | webhook guards (D2/D3)| `%{count: 1}`               |
  | `[:client, :error]`        | Pipeline.Session      | `%{count: 1}`               |

  `[:client, :error]` metadata carries `kind` (`:stt` | `:tts` | `:llm`),
  the failure `reason`, and `call_id` when known.
  """

  require Logger

  @type event_name :: [atom(), ...]
  @type measurements :: %{optional(atom()) => number()}
  @type metadata :: %{optional(atom()) => term()}

  @doc "Emitted when a RoomCoordinator finishes initializing."
  @spec room_started(metadata()) :: :ok
  def room_started(metadata), do: execute([:room, :started], %{count: 1}, metadata)

  @doc "Emitted when a RoomCoordinator terminates (any reason)."
  @spec room_terminated(metadata()) :: :ok
  def room_terminated(metadata), do: execute([:room, :terminated], %{count: 1}, metadata)

  @doc "Emitted after a participant is admitted. Measurement: participants present after the join."
  @spec participant_joined(metadata(), pos_integer()) :: :ok
  def participant_joined(metadata, participants) do
    execute([:participant, :joined], %{participants: participants}, metadata)
  end

  @doc "Emitted after a participant is removed. Measurement: participants remaining."
  @spec participant_left(metadata(), non_neg_integer()) :: :ok
  def participant_left(metadata, participants) do
    execute([:participant, :left], %{participants: participants}, metadata)
  end

  @doc "Emitted per dropped packet for a slow subscriber on the SFU path."
  @spec sfu_packet_dropped(metadata(), non_neg_integer()) :: :ok
  def sfu_packet_dropped(metadata, queue_len) do
    # queue_len rides in metadata to match the shape D6's backpressure tests
    # pin; the count measurement is the drop counter itself.
    execute([:sfu, :packet_dropped], %{count: 1}, Map.put(metadata, :queue_len, queue_len))
  end

  @doc "Emitted when a bounded queue sheds its oldest entry (drop policy: drop-oldest)."
  @spec queue_drop(metadata()) :: :ok
  def queue_drop(metadata), do: execute([:queue, :drop], %{count: 1}, metadata)

  @doc "Emitted when an inbound carrier webhook or admin request is rejected at the trust boundary."
  @spec webhook_rejected(metadata()) :: :ok
  def webhook_rejected(metadata), do: execute([:webhook, :rejected], %{count: 1}, metadata)

  @doc "Emitted when an STT, TTS or LLM provider client fails to start or errors."
  @spec client_error(:stt | :tts | :llm, metadata()) :: :ok
  def client_error(kind, metadata) when kind in [:stt, :tts, :llm] do
    execute([:client, :error], %{count: 1}, Map.put(metadata, :kind, kind))
  end

  defp execute(event, measurements, metadata) do
    :telemetry.execute(event, measurements, metadata)
  rescue
    e ->
      # A broken handler must never take down the media/control path.
      Logger.error("Telemetry execute failed for #{inspect(event)}: #{Exception.message(e)}")
  end
end
