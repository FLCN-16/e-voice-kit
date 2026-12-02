defmodule EVoiceKit.Rooms.RoomCoordinatorTest do
  use ExUnit.Case, async: true

  alias EVoiceKit.Participants.Participant
  alias EVoiceKit.Rooms.RoomCoordinator

  setup do
    # Start an un-named RoomCoordinator for test isolation
    room_name = "test_room_#{:crypto.strong_rand_bytes(4) |> Base.encode16()}"
    {:ok, pid} = GenServer.start_link(RoomCoordinator, {room_name, [max_participants: 2]})
    %{coordinator: pid, room_name: room_name}
  end

  describe "RoomCoordinator lifecycle & operations" do
    test "admits participants and returns snapshot", %{coordinator: coord} do
      assert {:ok, alice} = RoomCoordinator.join_participant(coord, "alice")
      assert alice.identity == "alice"
      assert is_binary(alice.participant_sid)

      assert {:ok, bob} = RoomCoordinator.join_participant(coord, "bob")
      assert bob.identity == "bob"

      participants = RoomCoordinator.list_participants(coord)
      assert length(participants) == 2
      identities = Enum.map(participants, & &1.identity)
      assert "alice" in identities
      assert "bob" in identities
    end

    test "rejects untrusted track kinds without creating atoms", %{coordinator: coord} do
      {:ok, participant} = RoomCoordinator.join_participant(coord, "publisher")
      before = :erlang.system_info(:atom_count)
      kind = "untrusted-kind-#{System.unique_integer()}"
      assert {:error, :unsupported_track_kind} =
               RoomCoordinator.publish_track(coord, participant.participant_sid, %{kind: kind})
      assert :erlang.system_info(:atom_count) == before
    end

    test "rejects subscriptions to missing tracks", %{coordinator: coord} do
      {:ok, participant} = RoomCoordinator.join_participant(coord, "subscriber")
      assert {:error, :track_not_found} =
               RoomCoordinator.subscribe_track(coord, participant.participant_sid, "missing-track", self())
    end

    test "handles join idempotency", %{coordinator: coord} do
      assert {:ok, alice1} = RoomCoordinator.join_participant(coord, "alice")
      assert {:ok, alice2} = RoomCoordinator.join_participant(coord, "alice")
      assert alice1.participant_sid == alice2.participant_sid
      assert length(RoomCoordinator.list_participants(coord)) == 1
    end

    test "enforces max participants limit", %{coordinator: coord} do
      assert {:ok, _} = RoomCoordinator.join_participant(coord, "user1")
      assert {:ok, _} = RoomCoordinator.join_participant(coord, "user2")
      assert {:error, :room_full} = RoomCoordinator.join_participant(coord, "user3")
    end

    test "publishes and unpublishes tracks", %{coordinator: coord} do
      {:ok, alice} = RoomCoordinator.join_participant(coord, "alice")
      sid = alice.participant_sid

      assert {:ok, track_sid} =
               RoomCoordinator.publish_track(coord, sid, %{kind: "audio", source: "microphone"})

      assert String.starts_with?(track_sid, "TR_")

      # Unpublish track
      assert :ok = RoomCoordinator.unpublish_track(coord, track_sid)
    end

    test "holds participant in :reconnecting when session process dies (D5)", %{coordinator: coord} do
      # Spawn a temporary process representing participant session
      test_session = spawn(fn -> receive do: (:stop -> :ok) end)

      {:ok, user} = RoomCoordinator.join_participant(coord, "transient_user", session_pid: test_session)
      assert length(RoomCoordinator.list_participants(coord)) == 1

      # Kill session process
      Process.exit(test_session, :kill)
      :timer.sleep(20)

      # D5: an unclean drop (no goodbye) parks the participant in :reconnecting
      # instead of removing them — membership, tracks and subscriptions are held
      # for the reconnect window. Window-expiry teardown and resume are covered
      # by the signaling reconnect tests.
      assert [%Participant{participant_sid: sid, state: :reconnecting}] =
               RoomCoordinator.list_participants(coord)

      assert sid == user.participant_sid
    end

    test "isolates identical room names across tenants" do
      room_name = "shared-room-#{System.unique_integer([:positive])}"
      {:ok, tenant_a_pid} = RoomCoordinator.start_link(room_name, tenant_id: "tenant-a")
      {:ok, tenant_b_pid} = RoomCoordinator.start_link(room_name, tenant_id: "tenant-b")

      assert {:ok, ^tenant_a_pid} = EVoiceKit.Rooms.Registry.lookup("tenant-a", room_name)
      assert {:ok, ^tenant_b_pid} = EVoiceKit.Rooms.Registry.lookup("tenant-b", room_name)
      refute tenant_a_pid == tenant_b_pid

      GenServer.stop(tenant_a_pid)
      GenServer.stop(tenant_b_pid)
    end

    test "supports child_spec and dynamic supervisor invocation" do
      room_name = "dyn_room_#{:crypto.strong_rand_bytes(4) |> Base.encode16()}"
      assert %{id: {RoomCoordinator, key}} = RoomCoordinator.child_spec({room_name, []})
      assert is_binary(key)
      assert {:ok, pid} = RoomCoordinator.start_link({room_name, [max_participants: 5]})
      assert is_pid(pid)
      assert is_pid(RoomCoordinator.get_router(pid))
    end
  end

  # Broadcast sink standing in for a signaling session (D4): forwards every
  # {:room_broadcast, type, payload} to the test process, tagged with its pid.
  # Unlinked on purpose — a killed collector must not take the test down.
  defp start_collector do
    parent = self()

    spawn(fn ->
      collector_loop(parent)
    end)
  end

  defp collector_loop(parent) do
    receive do
      {:room_broadcast, type, payload} ->
        send(parent, {:broadcast, self(), type, payload})
        collector_loop(parent)

      :stop ->
        :ok
    end
  end

  defp drain_broadcasts do
    receive do
      {:broadcast, _, _, _} -> drain_broadcasts()
    after
      0 -> :ok
    end
  end

  describe "room-state broadcast (D4)" do
    test "broadcasts participant_joined to all sessions on join", %{coordinator: coord, room_name: room_name} do
      c1 = start_collector()
      c2 = start_collector()

      assert {:ok, _alice} = RoomCoordinator.join_participant(coord, "alice", session_pid: c1)
      assert {:ok, _bob} = RoomCoordinator.join_participant(coord, "bob", session_pid: c2)

      # The earlier session hears about the later join; each joiner is told
      # about its own admission too. Payload shape per the D4 contract.
      assert_receive {:broadcast, ^c1, :participant_joined,
                      %{"room" => ^room_name, "participant" => %{"identity" => "alice", "metadata" => %{}}}}

      assert_receive {:broadcast, ^c1, :participant_joined,
                      %{"room" => ^room_name, "participant" => %{"identity" => "bob", "metadata" => %{}}}}

      assert_receive {:broadcast, ^c2, :participant_joined,
                      %{"room" => ^room_name, "participant" => %{"identity" => "bob", "metadata" => %{}}}}
    end

    test "broadcasts track_published and track_unpublished on publish/unpublish", %{
      coordinator: coord,
      room_name: room_name
    } do
      c1 = start_collector()
      c2 = start_collector()

      assert {:ok, alice} = RoomCoordinator.join_participant(coord, "alice", session_pid: c1)
      assert {:ok, _} = RoomCoordinator.join_participant(coord, "bob", session_pid: c2)
      drain_broadcasts()

      assert {:ok, track_sid} =
               RoomCoordinator.publish_track(coord, alice.participant_sid, %{kind: "audio"})

      assert_receive {:broadcast, ^c2, :track_published,
                      %{
                        "room" => ^room_name,
                        "participant" => %{"identity" => "alice"},
                        "track" => %{"sid" => ^track_sid, "type" => "audio", "muted" => false}
                      }}

      assert :ok = RoomCoordinator.unpublish_track(coord, track_sid)

      assert_receive {:broadcast, ^c2, :track_unpublished,
                      %{
                        "room" => ^room_name,
                        "participant" => %{"identity" => "alice"},
                        "track" => %{"sid" => ^track_sid, "type" => "audio", "muted" => false}
                      }}
    end

    test "broadcasts implicit track_unpublished then participant_left on leave", %{
      coordinator: coord,
      room_name: room_name
    } do
      c1 = start_collector()
      c2 = start_collector()

      assert {:ok, alice} = RoomCoordinator.join_participant(coord, "alice", session_pid: c1)
      assert {:ok, _} = RoomCoordinator.join_participant(coord, "bob", session_pid: c2)

      assert {:ok, track_sid} =
               RoomCoordinator.publish_track(coord, alice.participant_sid, %{kind: "audio"})

      drain_broadcasts()

      assert :ok = RoomCoordinator.leave_participant(coord, alice.participant_sid)

      # Tracks disappear before the participant does
      assert_receive {:broadcast, ^c2, :track_unpublished,
                      %{"room" => ^room_name, "track" => %{"sid" => ^track_sid}}}

      assert_receive {:broadcast, ^c2, :participant_left,
                      %{"room" => ^room_name, "participant" => %{"identity" => "alice"}}}

      refute_receive {:broadcast, ^c2, :participant_joined, _}
    end

    test "skips dead session pids without erroring the broadcast", %{coordinator: coord} do
      c1 = start_collector()
      c2 = start_collector()

      assert {:ok, alice} = RoomCoordinator.join_participant(coord, "alice", session_pid: c1)
      assert {:ok, _bob} = RoomCoordinator.join_participant(coord, "bob", session_pid: c2)

      # c2 dies without a clean leave; D5 parks bob in :reconnecting (membership
      # held for the reconnect window), so no participant_left is broadcast at
      # drop time — it arrives only if the window expires.
      Process.exit(c2, :kill)

      refute_receive {:broadcast, ^c1, :participant_left, _}, 200

      drain_broadcasts()

      # Publishing still fans out to the surviving session — no error, no dead
      # pid: bob's dead session in the broadcast list is silently skipped
      assert {:ok, track_sid} =
               RoomCoordinator.publish_track(coord, alice.participant_sid, %{kind: "audio"})

      assert_receive {:broadcast, ^c1, :track_published, %{"track" => %{"sid" => ^track_sid}}}
      refute_receive {:broadcast, _, :track_published, _}
    end
  end
end
