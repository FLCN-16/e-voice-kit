defmodule EVoiceKit.Rooms.RoomLifecycleTest do
  use ExUnit.Case, async: true

  alias EVoiceKit.Rooms.{Registry, RoomCoordinator}
  alias EVoiceKit.Rooms.RoomDynamicSupervisor
  alias EVoiceKit.SFU.Router

  # Short reaper timeout used by these tests (seconds; fractional values allowed)
  @empty_timeout 0.1

  setup do
    room_name = "lifecycle_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

    # start_link defaults the via-tuple name to Registry.via_tuple(tenant, room_name)
    {:ok, coord} = RoomCoordinator.start_link(room_name, empty_timeout: @empty_timeout)

    %{coord: coord, room_name: room_name}
  end

  describe "empty-room reaping" do
    test "reaps coordinator, router and ETS table after empty_timeout", %{
      coord: coord,
      room_name: room_name
    } do
      {:ok, participant} = RoomCoordinator.join_participant(coord, "alice")
      router_pid = RoomCoordinator.get_router(coord)
      route_table = Router.route_table(router_pid)

      assert is_reference(route_table)
      assert Registry.lookup(room_name) == {:ok, coord}

      :ok = RoomCoordinator.leave_participant(coord, participant.participant_sid)

      # Timer armed: the room is still alive and registered before expiry
      assert Process.alive?(coord)
      assert Registry.lookup(room_name) == {:ok, coord}

      wait_until(fn -> not Process.alive?(coord) end, 2_000)

      wait_until(fn -> Registry.lookup(room_name) == {:error, :not_found} end, 2_000)
      refute Process.alive?(router_pid)
      assert :ets.info(route_table) == :undefined
    end

    test "a reaped room is not restarted by the dynamic supervisor" do
      room_name = "lifecycle_sup_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

      {:ok, coord} = RoomDynamicSupervisor.start_room(room_name, empty_timeout: @empty_timeout)
      {:ok, participant} = RoomCoordinator.join_participant(coord, "alice")

      :ok = RoomCoordinator.leave_participant(coord, participant.participant_sid)

      wait_until(fn -> Registry.lookup(room_name) == {:error, :not_found} end, 2_000)

      # restart: :transient must not resurrect a normally-exited coordinator
      Process.sleep(100)
      assert Registry.lookup(room_name) == {:error, :not_found}
    end

    test "a join during the teardown window is rejected with room_closed, not a crash", %{
      coord: coord
    } do
      {:ok, participant} = RoomCoordinator.join_participant(coord, "alice")
      :ok = RoomCoordinator.leave_participant(coord, participant.participant_sid)

      # Phase one of teardown marks the room terminating and holds a short drain
      # window before the process exits; a join inside it gets the defined error.
      wait_until(fn -> :sys.get_state(coord, 5_000).terminating end, 2_000)

      assert {:error, :room_closed} = RoomCoordinator.join_participant(coord, "late")
    end

    test "joins racing teardown always receive defined results", %{coord: coord, room_name: room_name} do
      {:ok, participant} = RoomCoordinator.join_participant(coord, "alice")
      :ok = RoomCoordinator.leave_participant(coord, participant.participant_sid)

      results =
        1..20
        |> Task.async_stream(
          fn _ -> RoomCoordinator.join_participant(room_name, "racer") end,
          max_concurrency: 20,
          timeout: 5_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      # Every racer gets a defined reply: admitted, rejected at the closing door,
      # or room already reaped (re-creatable) — never a crash.
      Enum.each(results, fn result ->
        assert result in [{:error, :room_closed}, {:error, :not_found}] or
                 (match?({:ok, _}, result) and is_struct(elem(result, 1)))
      end)

      # The room ends in a defined state: either reaped, or alive with a racer in it
      case Registry.lookup(room_name) do
        {:error, :not_found} -> :ok
        {:ok, coord} -> assert Process.alive?(coord)
      end
    end

    test "joining before expiry cancels the timer", %{coord: coord, room_name: room_name} do
      {:ok, first} = RoomCoordinator.join_participant(coord, "alice")
      :ok = RoomCoordinator.leave_participant(coord, first.participant_sid)

      state = :sys.get_state(coord, 5_000)
      refute is_nil(state.empty_timer_ref)
      refute state.terminating

      # Re-join inside the window cancels the pending reaper
      {:ok, _second} = RoomCoordinator.join_participant(coord, "bob")

      state = :sys.get_state(coord, 5_000)
      assert is_nil(state.empty_timer_ref)
      refute state.terminating

      # The room outlives the original timeout with the timer cancelled
      Process.sleep(trunc(@empty_timeout * 1000) + 150)
      assert Process.alive?(coord)
      assert Registry.lookup(room_name) == {:ok, coord}
      assert length(RoomCoordinator.list_participants(coord)) == 1
    end
  end

  defp wait_until(fun, timeout, started_at \\ nil) do
    started_at = started_at || System.monotonic_time(:millisecond)

    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) - started_at > timeout do
        flunk("condition not met within #{timeout}ms")
      end

      Process.sleep(10)
      wait_until(fun, timeout, started_at)
    end
  end
end
