defmodule EVoiceKit.Pipeline.BoundedQueue do
  @moduledoc """
  Bounded queues for the voice pipeline (spec D6).

  Every queue this build touches has a name, a configured maximum, a defined
  drop policy, and a counter. Two shapes cover the two kinds of queue:

  - **Owned queue** (`new/4` + `push/2`): an explicit `:queue` held in a
    process state (the egress `audio_queue` in `PeerConnectionOwner`).
    Drop policy is **drop-oldest**: when the bound is exceeded, the oldest
    buffered item is discarded to make room.

  - **Mailbox gate** (`admit/5`): a sender-side check on another process's
    mailbox (STT/TTS provider clients, whose outbound queue *is* their
    WebSockex/GenServer mailbox — the owner drains it, so the only way to
    bound it is at the sender). Drop policy is **drop-newest-at-the-gate**:
    beyond the bound the new message is discarded instead of sent, which is
    the same policy the `SFU.Router` inbound cap uses, and keeps the mailbox
    at or below the bound (bounded memory) rather than shedding the freshest
    audio an unbounded mailbox would keep.

  Both paths emit `[:queue, :drop]` telemetry with a `count` measurement and
  `name`/`direction` metadata, which observability (D7) surfaces as the
  `queue_drop_total{name, direction}` counter. A drop degrades media
  (audio/text is lost); memory does not grow.
  """

  @default_max 200

  @enforce_keys [:queue, :max, :name, :direction]
  defstruct [:queue, :max, :name, :direction, dropped: 0]

  @type name :: String.t()
  @type direction :: :outbound_audio | :outbound_text | :egress
  @type queue_class :: :stt_client | :tts_client | :egress_audio

  @type t :: %__MODULE__{
          queue: :queue.queue(),
          max: pos_integer(),
          name: name(),
          direction: direction(),
          dropped: non_neg_integer()
        }

  @doc """
  Configured maximum for a queue class. Reads `config :e_voice_kit,
  :queue_bounds` (a keyword list); unknown classes fall back to the list's
  `:default`, then to #{@default_max}.
  """
  @spec max_for(queue_class()) :: pos_integer()
  def max_for(class) do
    bounds = Application.get_env(:e_voice_kit, :queue_bounds, [])
    Keyword.get(bounds, class, Keyword.get(bounds, :default, @default_max))
  end

  @doc """
  Creates an owned bounded queue. `class` selects the configured maximum;
  `name` and `direction` label the `[:queue, :drop]` telemetry.
  """
  @spec new(name(), direction(), queue_class()) :: t()
  def new(name, direction, class) do
    %__MODULE__{queue: :queue.new(), max: max_for(class), name: name, direction: direction}
  end

  @doc """
  Pushes an item with a drop-oldest policy. Returns `{queue, dropped_count}`;
  emits one `[:queue, :drop]` event per dropped item.
  """
  @spec push(t(), term()) :: {t(), non_neg_integer()}
  def push(%__MODULE__{} = bq, item) do
    cond do
      :queue.len(bq.queue) < bq.max ->
        {%{bq | queue: :queue.in(item, bq.queue)}, 0}

      not :queue.is_empty(bq.queue) ->
        # At the bound: discard the oldest buffered item to make room.
        bq = %{bq | queue: :queue.drop(bq.queue), dropped: bq.dropped + 1}
        emit_drop(bq.name, bq.direction, 1)
        {bq, dropped} = push(bq, item)
        {bq, dropped + 1}

      true ->
        # max == 0: nothing can ever be buffered.
        bq = %{bq | dropped: bq.dropped + 1}
        emit_drop(bq.name, bq.direction, 1)
        {bq, 1}
    end
  end

  @doc "Pops the oldest item: `{{:value, item}, queue}` or `{:empty, queue}`."
  @spec pop(t()) :: {{:value, term()}, t()} | {:empty, t()}
  def pop(%__MODULE__{} = bq) do
    case :queue.out(bq.queue) do
      {{:value, item}, queue} -> {{:value, item}, %{bq | queue: queue}}
      {:empty, queue} -> {:empty, %{bq | queue: queue}}
    end
  end

  @doc "Current buffered length."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{queue: queue}), do: :queue.len(queue)

  @doc "Drops the buffer but keeps the bound, labels, and the dropped-items counter."
  @spec clear(t()) :: t()
  def clear(%__MODULE__{} = bq), do: %{bq | queue: :queue.new()}

  @doc """
  Sender-side mailbox gate: returns `:ok` when the target's mailbox is below
  the bound for `class`, so the caller may perform the actual send; returns
  `{:error, :queue_overloaded}` (and counts a drop) when it is at or past the
  bound. The depth check is advisory against a concurrent sender — the same
  TOCTOU window as the `SFU.Router` cap — but the sender-side serialisation
  keeps the mailbox at approximately the bound under sustained flood.
  """
  @spec admit(pid(), name(), direction(), queue_class()) :: :ok | {:error, :queue_overloaded}
  def admit(pid, name, direction, class) when is_pid(pid) do
    max = max_for(class)

    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len >= max ->
        emit_drop(name, direction, 1)
        {:error, :queue_overloaded}

      _ ->
        :ok
    end
  end

  defp emit_drop(name, direction, count) do
    :telemetry.execute([:queue, :drop], %{count: count}, %{name: name, direction: direction})
  end
end
