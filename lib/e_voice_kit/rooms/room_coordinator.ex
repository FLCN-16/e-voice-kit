defmodule EVoiceKit.Rooms.RoomCoordinator do
  @moduledoc """
  Control-plane coordinator for an active communication room.
  Manages participant admission, presence, track metadata, and lifecycle events.
  Owns a dedicated SFU Router instance for the room's media routing.

  CRITICAL PERFORMANCE RULE (Technical Design Section 6):
  RoomCoordinator is a control-plane owner only. It must NEVER serialize or handle
  individual RTP media packets. Media packets are handled directly by the SFU Router.
  """

  use GenServer
  require Logger

  alias EVoiceKit.Participants.Participant
  alias EVoiceKit.Rooms.{Registry, Room}
  alias EVoiceKit.SFU.{Router, UpTrack}
  alias EVoiceKit.Telemetry

  # Grace window between marking the room terminating and the actual process exit,
  # so join calls already in flight receive {:error, :room_closed} instead of a
  # transport-level crash when the coordinator goes away.
  @teardown_drain_ms 50

  # D5: how long an uncleanly disconnected participant's membership, subscriptions
  # and track metadata are held while they reconnect. Configurable via the
  # `:reconnect_window_ms` app env (or per-room start opts); `:infinity` disables expiry.
  @default_reconnect_window_ms 30_000

  defstruct [
    :room,
    :router_pid,
    participants: %{},
    identities: %{},
    tracks: %{},
    monitors: %{},
    subscriptions: %{},
    reconnect_timers: %{},
    reconnect_window_ms: @default_reconnect_window_ms,
    terminating: false,
    empty_timer_ref: nil
  ]

  # --- Child Spec & Client API ---

  def child_spec({room_name, opts}) when is_binary(room_name) do
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    key = Registry.room_key(tenant_id, room_name)

    %{
      id: {__MODULE__, key},
      start: {__MODULE__, :start_link, [{room_name, opts}]},
      restart: :transient
    }
  end

  def child_spec(room_name) when is_binary(room_name) do
    child_spec({room_name, []})
  end

  def start_link({room_name, opts}) when is_binary(room_name) do
    start_link(room_name, opts)
  end

  def start_link(room_name, opts \\ []) when is_binary(room_name) do
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    name = Keyword.get(opts, :name, Registry.via_tuple(tenant_id, room_name))
    GenServer.start_link(__MODULE__, {room_name, opts}, name: name)
  end

  @doc """
  Admits a participant into the room with idempotency checks and capacity limits.
  """
  def join_participant(server, identity, opts \\ []) do
    call(server, {:join_participant, identity, opts})
  end

  @doc """
  Removes a participant from the room and tears down their published tracks.
  """
  def leave_participant(server, participant_sid) do
    call(server, {:leave_participant, participant_sid})
  end

  @doc """
  Puts a participant whose signaling session died without a goodbye into the
  `:reconnecting` state (D5): membership, published tracks and router
  subscriptions are held for the reconnect window instead of being torn down.
  A reconnecting participant still counts as present, so D1's empty-room timer
  cannot reap the room while the window is open.

  `opts[:session_pid]` (the dying session) must match the participant's recorded
  session pid — a stale zombie session cannot park a participant that already
  resumed through a new one.
  """
  def mark_reconnecting(server, participant_sid, opts \\ []) do
    call(server, {:mark_reconnecting, participant_sid, Keyword.get(opts, :session_pid)})
  end

  @doc """
  Resumes a participant in the `:reconnecting` window (D5): reattaches the new
  session pid, cancels the window timer and returns `{:ok, participant,
  subscriptions}` so the resumed session can restore subscriptions against a
  fresh peer connection. Errors with `:not_reconnecting` once the window expired.
  """
  def resume_participant(server, identity, opts \\ []) do
    call(server, {:resume_participant, identity, opts})
  end

  @doc """
  Registers a published track metadata under the participant and attaches an UpTrack to the room router.
  """
  def publish_track(server, participant_sid, track_params) do
    call(server, {:publish_track, participant_sid, track_params})
  end

  @doc """
  Subscribes a participant sink process to an UpTrack.
  """
  def subscribe_track(server, subscriber_sid, track_sid, sink_pid, opts \\ []) do
    call(server, {:subscribe_track, subscriber_sid, track_sid, sink_pid, opts})
  end

  @doc """
  Unpublishes a track from the room and router.
  """
  def unpublish_track(server, track_sid) do
    call(server, {:unpublish_track, track_sid})
  end

  @doc """
  Returns current room snapshot.
  """
  def get_room(server) do
    call(server, :get_room)
  end

  @doc """
  Returns the room's SFU Router PID.
  """
  def get_router(server) do
    call(server, :get_router)
  end

  @doc """
  Lists all active participants in the room.
  """
  def list_participants(server) do
    call(server, :list_participants)
  end

  # Helper for calling by pid or room name
  defp call(server, msg) when is_pid(server), do: GenServer.call(server, msg)

  defp call(room_name, msg) when is_binary(room_name) do
    case Registry.lookup(room_name) do
      {:ok, pid} -> GenServer.call(pid, msg)
      err -> err
    end
  end

  # --- GenServer Callbacks ---

  @impl true
  def init({room_name, opts}) do
    # Trap exits so terminate/2 (and thus the [:room, :terminated] event) runs
    # on every deliberate {:stop, _} exit, not only on crashes.
    Process.flag(:trap_exit, true)

    room = Room.new(room_name, opts)
    {:ok, router_pid} = Router.start_link()

    reconnect_window_ms =
      Keyword.get(opts, :reconnect_window_ms) ||
        Application.get_env(:e_voice_kit, :reconnect_window_ms, @default_reconnect_window_ms)

    Logger.info("RoomCoordinator started for room #{room_name} (sid: #{room.room_sid})")

    Telemetry.room_started(%{
      room: room_name,
      room_sid: room.room_sid,
      tenant_id: Keyword.get(opts, :tenant_id, "default")
    })

    state = %__MODULE__{
      room: room,
      router_pid: router_pid,
      participants: %{},
      identities: %{},
      tracks: %{},
      monitors: %{},
      reconnect_window_ms: reconnect_window_ms
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:get_room, _from, state) do
    {:reply, state.room, state}
  end

  @impl true
  def handle_call(:get_router, _from, state) do
    {:reply, state.router_pid, state}
  end

  @impl true
  def handle_call(:list_participants, _from, state) do
    participants = Map.values(state.participants)
    {:reply, participants, state}
  end

  @impl true
  def handle_call({:join_participant, identity, opts}, _from, state) do
    cond do
      state.terminating ->
        # Teardown in progress: late joiners get a defined rejection, not a crash
        {:reply, {:error, :room_closed}, state}

      Map.has_key?(state.identities, identity) ->
        # Idempotent re-join: return existing participant. If the prior session died
        # without a goodbye and is still inside its reconnect window, the join acts
        # as a resume — old clients that simply re-join with join_room reattach
        # instead of colliding with a held membership.
        existing_sid = Map.get(state.identities, identity)
        existing = Map.get(state.participants, existing_sid)

        {participant, new_state} =
          maybe_reattach_reconnecting(state, existing_sid, existing, Keyword.get(opts, :session_pid))

        {:reply, {:ok, participant}, new_state}

      map_size(state.participants) >= state.room.max_participants ->
        {:reply, {:error, :room_full}, state}

      true ->
        participant = Participant.new(identity, opts)
        sid = participant.participant_sid

        # Monitor participant session pid if supplied
        monitors =
          if is_pid(participant.session_pid) do
            ref = Process.monitor(participant.session_pid)
            Map.put(state.monitors, ref, sid)
          else
            state.monitors
          end

        new_participants = Map.put(state.participants, sid, %{participant | state: :connected})
        new_identities = Map.put(state.identities, identity, sid)

        new_state = %{
          state
          | participants: new_participants,
            identities: new_identities,
            monitors: monitors
        }

        Logger.info("Participant joined room #{state.room.name}: #{identity} (#{sid})")

        Telemetry.participant_joined(
          %{room: state.room.name, identity: identity, participant_sid: sid},
          map_size(new_participants)
        )

        # D4: broadcast the admission to every connected signaling session
        # (including the joiner's) so peers learn about each other.
        broadcast(new_state, :participant_joined, participant_payload(state.room.name, participant))

        # 0 -> 1 transition: the room is occupied again, so the empty timer is no longer armed
        {:reply, {:ok, participant}, maybe_cancel_empty_timer(new_state)}
    end
  end

  @impl true
  def handle_call({:leave_participant, participant_sid}, _from, state) do
    new_state = remove_participant(state, participant_sid)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call({:mark_reconnecting, participant_sid, session_pid}, _from, state) do
    new_state = do_mark_reconnecting(state, participant_sid, session_pid)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call({:resume_participant, identity, opts}, _from, state) do
    case Map.get(state.identities, identity) do
      nil ->
        {:reply, {:error, :participant_not_found}, state}

      sid ->
        case Map.get(state.participants, sid) do
          %Participant{state: :reconnecting} = participant ->
            new_state = reattach_session(state, sid, participant, Keyword.get(opts, :session_pid))
            resumed = Map.get(new_state.participants, sid)
            {:reply, {:ok, resumed, subscription_list(new_state, sid)}, new_state}

          _participant ->
            {:reply, {:error, :not_reconnecting}, state}
        end
    end
  end

  @impl true
  def handle_call({:publish_track, participant_sid, track_params}, _from, state) do
    case Map.get(state.participants, participant_sid) do
      nil ->
        {:reply, {:error, :participant_not_found}, state}

      participant ->
        kind_str = Map.get(track_params, :kind, "audio")
        kind_atom =
          case kind_str do
            "audio" -> :audio
            :audio -> :audio
            "video" -> :video
            :video -> :video
            _ -> nil
          end

        if is_nil(kind_atom) do
          {:reply, {:error, :unsupported_track_kind}, state}
        else
          track_sid = generate_sid("TR_")
          track_info = %{
            track_sid: track_sid,
            publisher_sid: participant_sid,
            kind: Atom.to_string(kind_atom),
            source: Map.get(track_params, :source, "microphone"),
            muted: false
          }

          up_track =
            UpTrack.new(track_sid, participant_sid,
              kind: kind_atom,
              codec: Map.get(track_params, :codec, if(kind_atom == :audio, do: :pcmu, else: :vp8)),
              clock_rate: Map.get(track_params, :clock_rate, if(kind_atom == :audio, do: 8000, else: 90000)),
              ssrc: Map.get(track_params, :ssrc, 0),
              payload_type: Map.get(track_params, :payload_type, 111)
            )

          case Router.register_up_track(state.router_pid, up_track) do
            :ok ->
              updated_participant = %{participant | tracks: Map.put(participant.tracks, track_sid, track_info)}
              new_state = %{
                state
                | participants: Map.put(state.participants, participant_sid, updated_participant),
                  tracks: Map.put(state.tracks, track_sid, track_info)
              }

              Logger.info("Track published in #{state.room.name}: #{track_sid} by #{participant_sid}")

              # D4: broadcast the publication commit to all connected sessions
              broadcast(new_state, :track_published, track_payload(state.room.name, updated_participant, track_info))

              {:reply, {:ok, track_sid}, new_state}

            {:error, reason} ->
              {:reply, {:error, reason}, state}
          end
        end
    end
  end

  @impl true
  def handle_call({:subscribe_track, subscriber_sid, track_sid, sink_pid, opts}, _from, state) do
    cond do
      not Map.has_key?(state.participants, subscriber_sid) ->
        {:reply, {:error, :subscriber_not_found}, state}

      not Map.has_key?(state.tracks, track_sid) ->
        {:reply, {:error, :track_not_found}, state}

      not is_pid(sink_pid) or not Process.alive?(sink_pid) ->
        {:reply, {:error, :invalid_subscriber_sink}, state}

      true ->
        case Router.subscribe(state.router_pid, subscriber_sid, track_sid, sink_pid, opts) do
          {:ok, down_track} ->
            # Record subscription metadata so a resumed session (D5) can restore
            # subscriptions against its fresh peer connection.
            subscriptions =
              Map.update(state.subscriptions, subscriber_sid, %{track_sid => opts}, fn subs ->
                Map.put(subs, track_sid, opts)
              end)

            {:reply, {:ok, down_track}, %{state | subscriptions: subscriptions}}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @impl true
  def handle_call({:unpublish_track, track_sid}, _from, state) do
    case Map.get(state.tracks, track_sid) do
      nil ->
        {:reply, :ok, state}

      track_info ->
        publisher_sid = track_info.publisher_sid

        if is_pid(state.router_pid) do
          Router.unregister_up_track(state.router_pid, track_sid)
        end

        publisher = Map.get(state.participants, publisher_sid)

        updated_participants =
          case Map.get(state.participants, publisher_sid) do
            nil ->
              state.participants

            participant ->
              Map.put(
                state.participants,
                publisher_sid,
                %{participant | tracks: Map.delete(participant.tracks, track_sid)}
              )
          end

        new_state = %{
          state
          | participants: updated_participants,
            tracks: Map.delete(state.tracks, track_sid)
        }

        # D4: broadcast the unpublish commit to all connected sessions
        if publisher do
          broadcast(new_state, :track_unpublished, track_payload(state.room.name, publisher, track_info))
        end

        {:reply, :ok, new_state}
    end
  end

  # Handle participant process failure. An unclean drop (no goodbye) parks the
  # participant in :reconnecting instead of tearing membership down (D5).
  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {participant_sid, new_monitors} ->
        Logger.info(
          "Participant #{participant_sid} session process died (#{inspect(reason)}); cleaning up"
        )

        # The monitor is gone; the reconnecting hold (if any) is armed by
        # do_mark_reconnecting below.
        new_state = do_mark_reconnecting(%{state | monitors: new_monitors}, participant_sid, pid)
        {:noreply, new_state}
    end
  end

  # Empty-room timer expiry: deliberate teardown (D1). Phase one only marks the room
  # terminating and schedules the actual teardown with a zero delay, so join calls already
  # in the mailbox are answered with {:error, :room_closed} before the process exits.
  def handle_info(:empty_room_timeout, state) do
    cond do
      state.terminating ->
        {:noreply, state}

      map_size(state.participants) > 0 ->
        # Stale timer message after a re-join cancel race; the room is occupied again
        {:noreply, %{state | empty_timer_ref: nil}}

      true ->
        Logger.info(
          "Room #{state.room.name} (#{state.room.room_sid}) empty for #{state.room.empty_timeout}s; tearing down"
        )

        # D4/D5 channel: a server close broadcast (reason :room_empty) to connected
        # signaling sessions. Empty means no sessions remain today, but the hook
        # keeps the teardown path correct if a reconnecting session is reattached
        # to a room being torn down by another path.
        notify_sessions_close(state, :room_empty)

        # Short grace window so join calls already in flight are answered
        # {:error, :room_closed} by the terminating guard before the process exits.
        # Registry entry (via-tuple) is deregistered atomically by the normal exit.
        Process.send_after(self(), :teardown, @teardown_drain_ms)
        {:noreply, %{state | terminating: true, empty_timer_ref: nil}}
    end
  end

  def handle_info(:teardown, state) do
    Logger.info("Room #{state.room.name} terminated (empty)")

    if is_pid(state.router_pid) do
      Router.stop(state.router_pid)
    end

    # Normal exit: restart: :transient does not restart a cleanly exited child
    {:stop, :normal, %{state | router_pid: nil}}
  end

  # D5: the reconnect window closed without a resume — run the existing full
  # teardown (unpublish tracks, unsubscribe, remove membership, emit
  # participant_left; D1's empty timer arms if this was the last participant).
  def handle_info({:reconnect_window_expired, participant_sid}, state) do
    Logger.info(
      "Participant #{participant_sid} reconnect window expired in room #{state.room.name}; tearing down"
    )

    state = %{state | reconnect_timers: Map.delete(state.reconnect_timers, participant_sid)}

    case Map.get(state.participants, participant_sid) do
      %Participant{state: :reconnecting} ->
        {:noreply, remove_participant(state, participant_sid)}

      _participant ->
        # Resumed in time (or already gone) — stale timer, nothing to tear down
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # Room teardown (D1's empty-timer path and crashes all funnel through here)
  @impl true
  def terminate(reason, state) do
    Telemetry.room_terminated(%{
      room: state.room.name,
      room_sid: state.room.room_sid,
      reason: reason
    })

    :ok
  end

  # --- Internal Helpers ---

  defp remove_participant(state, participant_sid) do
    case Map.pop(state.participants, participant_sid) do
      {nil, _} ->
        state

      {participant, new_participants} ->
        new_identities = Map.delete(state.identities, participant.identity)

        # Remove this participant as a subscriber as well as a publisher.
        if is_pid(state.router_pid) do
          Router.unsubscribe_all(state.router_pid, participant_sid)
        end

        # Demonitor references for this participant
        cleaned_monitors =
          Enum.reduce(state.monitors, %{}, fn {ref, sid}, acc ->
            if sid == participant_sid do
              Process.demonitor(ref, [:flush])
              acc
            else
              Map.put(acc, ref, sid)
            end
          end)

        # Remove published tracks owned by this participant and unregister from SFU Router
        new_tracks =
          Enum.reduce(participant.tracks, state.tracks, fn {track_sid, _}, acc ->
            if is_pid(state.router_pid) do
              Router.unregister_up_track(state.router_pid, track_sid)
            end

            Map.delete(acc, track_sid)
          end)

        Logger.info("Participant left room #{state.room.name}: #{participant.identity}")

        Telemetry.participant_left(
          %{room: state.room.name, identity: participant.identity, participant_sid: participant_sid},
          map_size(new_participants)
        )

        # D4: implicit unpublishes first, then the leave event — peers see the
        # tracks disappear before the participant does.
        Enum.each(Map.values(participant.tracks), fn track_info ->
          broadcast(state, :track_unpublished, track_payload(state.room.name, participant, track_info))
        end)

        broadcast(state, :participant_left, participant_payload(state.room.name, participant))

        new_state = %{
          state
          | participants: new_participants,
            identities: new_identities,
            tracks: new_tracks,
            monitors: cleaned_monitors,
            subscriptions: Map.delete(state.subscriptions, participant_sid)
        }

        # An explicit leave also cancels any pending reconnect window for the sid
        new_state = cancel_reconnect_timer(new_state, participant_sid)

        # 1 -> 0 transition: arm the room's empty_timeout reaper
        if map_size(new_participants) == 0 and not new_state.terminating do
          arm_empty_timer(new_state)
        else
          new_state
        end
    end
  end

  defp arm_empty_timer(%{room: room} = state) do
    # empty_timeout is in seconds; fractional values (used by tests) are honoured too
    ref = Process.send_after(self(), :empty_room_timeout, trunc(room.empty_timeout * 1000))
    %{state | empty_timer_ref: ref}
  end

  defp maybe_cancel_empty_timer(state) do
    case state.empty_timer_ref do
      nil ->
        state

      ref ->
        Process.cancel_timer(ref)
        %{state | empty_timer_ref: nil}
    end
  end

  # --- D5: reconnect window helpers ---

  # Park a participant whose session died without a goodbye. Idempotent: the
  # session terminate path and the coordinator's monitor :DOWN can both arrive
  # for the same death — the first call arms the window timer, later ones no-op.
  # A participant held in :reconnecting stays in the participants map, so D1's
  # empty-room timer cannot fire while the window is open.
  defp do_mark_reconnecting(%{terminating: true} = state, _participant_sid, _session_pid), do: state

  defp do_mark_reconnecting(state, participant_sid, session_pid) do
    case Map.get(state.participants, participant_sid) do
      %Participant{state: :reconnecting} ->
        state

      %Participant{session_pid: ^session_pid} = participant when is_pid(session_pid) ->
        Logger.info(
          "Participant #{participant_sid} dropped without goodbye in room #{state.room.name}; " <>
            "holding membership for reconnect window"
        )

        participant = %{participant | state: :reconnecting}
        participants = Map.put(state.participants, participant_sid, participant)
        %{state | participants: participants} |> arm_reconnect_timer(participant_sid)

      _other ->
        # Session pid does not match the recorded one (a zombie session's late
        # teardown after another session resumed)
        state
    end
  end

  defp arm_reconnect_timer(%{reconnect_window_ms: :infinity} = state, _participant_sid), do: state

  defp arm_reconnect_timer(%{reconnect_window_ms: window_ms} = state, participant_sid)
       when is_integer(window_ms) and window_ms > 0 do
    ref = Process.send_after(self(), {:reconnect_window_expired, participant_sid}, window_ms)
    %{state | reconnect_timers: Map.put(state.reconnect_timers, participant_sid, ref)}
  end

  defp cancel_reconnect_timer(state, participant_sid) do
    case Map.pop(state.reconnect_timers, participant_sid) do
      {nil, _} ->
        state

      {ref, timers} ->
        Process.cancel_timer(ref)
        %{state | reconnect_timers: timers}
    end
  end

  # Reattach a reconnecting (or stale-session) participant to a new session pid:
  # cancel the window timer, swap the monitor, and return the participant to
  # :connected. Shared by resume_participant and the idempotent join path.
  defp reattach_session(state, participant_sid, participant, new_session_pid) do
    state = cancel_reconnect_timer(state, participant_sid)

    monitors =
      Enum.reduce(state.monitors, %{}, fn {ref, sid}, acc ->
        if sid == participant_sid do
          Process.demonitor(ref, [:flush])
          acc
        else
          Map.put(acc, ref, sid)
        end
      end)

    monitors =
      if is_pid(new_session_pid) do
        Map.put(monitors, Process.monitor(new_session_pid), participant_sid)
      else
        monitors
      end

    participant = %{participant | state: :connected, session_pid: new_session_pid}

    %{
      state
      | participants: Map.put(state.participants, participant_sid, participant),
        monitors: monitors
    }
  end

  # Plain join_room hitting a participant still inside its reconnect window acts
  # as a resume (old clients never send the resume message). A :connected
  # participant is returned untouched — idempotent re-join semantics.
  defp maybe_reattach_reconnecting(state, _sid, nil, _new_session_pid), do: {nil, state}

  defp maybe_reattach_reconnecting(state, sid, %Participant{state: :reconnecting} = participant, session_pid) do
    new_state = reattach_session(state, sid, participant, session_pid)
    {Map.get(new_state.participants, sid), new_state}
  end

  defp maybe_reattach_reconnecting(state, _sid, participant, _new_session_pid), do: {participant, state}

  defp subscription_list(state, participant_sid) do
    case Map.get(state.subscriptions, participant_sid) do
      nil -> []
      subs -> Map.to_list(subs)
    end
  end

  # D4/D5 channel: notify connected signaling sessions of a server-initiated
  # close with a reason code. Fire-and-forget — a dead session pid is skipped.
  defp notify_sessions_close(state, reason) do
    Enum.each(state.participants, fn {_sid, participant} ->
      if is_pid(participant.session_pid) and Process.alive?(participant.session_pid) do
        send(participant.session_pid, {:server_close, reason})
      end
    end)
  end

  # --- D4: Room-state broadcast ---

  # Fan-out to every participant's signaling session. Plain send/2 keeps the
  # coordinator's commit path async — a slow or wedged socket can never block
  # admission. Dead session pids are skipped here; the coordinator's :DOWN
  # handling removes them from the broadcast list outright.
  defp broadcast(state, msg_type, payload) do
    state.participants
    |> Map.values()
    |> Enum.map(& &1.session_pid)
    |> Enum.uniq()
    |> Enum.each(fn pid ->
      if is_pid(pid) and Process.alive?(pid) do
        send(pid, {:room_broadcast, msg_type, payload})
      end
    end)
  end

  # Payload contract (spec D4): {room, participant: {identity, metadata},
  # track: {sid, type, muted}} — the track object appears on track_* events only.
  defp participant_payload(room_name, participant) do
    %{
      "room" => room_name,
      "participant" => %{"identity" => participant.identity, "metadata" => participant.metadata}
    }
  end

  defp track_payload(room_name, participant, track_info) do
    participant_payload(room_name, participant)
    |> Map.put("track", %{
      "sid" => track_info.track_sid,
      "type" => track_info.kind,
      "muted" => track_info.muted
    })
  end
  defp generate_sid(prefix) do
    prefix <> (:crypto.strong_rand_bytes(10) |> Base.encode16(case: :lower))
  end
end
