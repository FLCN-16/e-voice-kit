defmodule EVoiceKit.Pipeline.BackpressureTest do
  @moduledoc """
  D6 backpressure tests: flooding a slow STT client or the egress queue drops
  beyond the bound, node memory stays flat (bounded queue length), and every
  drop increments a counter visible as `[:queue, :drop]` / `[:sfu, :packet_dropped]`
  telemetry.
  """

  use ExUnit.Case, async: true

  alias EVoiceKit.Clients.DeepgramSTT
  alias EVoiceKit.Clients.CartesiaTTS
  alias EVoiceKit.Pipeline.BoundedQueue
  alias EVoiceKit.RTC.PeerConnectionOwner
  alias EVoiceKit.SFU.{Router, UpTrack}

  setup do
    queue_id = attach_telemetry([:queue, :drop])
    sfu_id = attach_telemetry([:sfu, :packet_dropped])

    on_exit(fn ->
      :telemetry.detach(queue_id)
      :telemetry.detach(sfu_id)
    end)

    :ok
  end

  describe "BoundedQueue owned queue (drop-oldest)" do
    test "keeps the newest max items and drops the oldest beyond the bound" do
      bq = struct(BoundedQueue, queue: :queue.new(), max: 3, name: "test.q", direction: :egress)

      {bq, dropped} =
        Enum.reduce(1..5, {bq, 0}, fn item, {bq, acc} ->
          {bq, d} = BoundedQueue.push(bq, item)
          {bq, acc + d}
        end)

      assert BoundedQueue.size(bq) == 3
      assert dropped == 2

      # Oldest (1, 2) were discarded; the buffer holds the newest three.
      assert {{:value, 3}, bq} = BoundedQueue.pop(bq)
      assert {{:value, 4}, bq} = BoundedQueue.pop(bq)
      assert {{:value, 5}, bq} = BoundedQueue.pop(bq)
      assert {:empty, _} = BoundedQueue.pop(bq)
    end

    test "every drop emits a named [:queue, :drop] telemetry event" do
      bq = struct(BoundedQueue, queue: :queue.new(), max: 2, name: "test.q2", direction: :egress)

      {bq, _} = BoundedQueue.push(bq, :a)
      {bq, _} = BoundedQueue.push(bq, :b)
      {bq, _} = BoundedQueue.push(bq, :c)

      assert bq.dropped == 1
      assert BoundedQueue.size(bq) == 2

      assert_receive {:telemetry_event, [:queue, :drop], %{count: 1},
                      %{name: "test.q2", direction: :egress}}
    end
  end

  describe "STT/TTS client mailbox gate" do
    test "flooding a slow STT client drops beyond the bound and keeps the mailbox flat" do
      # Stubbed slow client: a process that never consumes its mailbox.
      slow_client = spawn(fn -> Process.sleep(:infinity) end)
      bound = BoundedQueue.max_for(:stt_client)
      chunk = <<0::160*8>>

      # Fill the stub's mailbox exactly to the bound.
      for _ <- 1..bound, do: send(slow_client, :fill)
      wait_for_mailbox(slow_client, bound)

      # Sustained flood far beyond the bound: every send must be dropped and counted.
      flood = bound * 3
      assert flood > bound

      for _ <- 1..flood do
        assert {:error, :queue_overloaded} = DeepgramSTT.send_audio(slow_client, chunk)
      end

      # Memory stays flat: the mailbox never grew past the bound.
      assert {:message_queue_len, ^bound} = Process.info(slow_client, :message_queue_len)

      # Every drop incremented the named counter.
      for _ <- 1..flood do
        assert_receive {:telemetry_event, [:queue, :drop], %{count: 1},
                        %{name: "stt.deepgram", direction: :outbound_audio}}
      end

      refute_receive {:telemetry_event, [:queue, :drop], _, %{name: "stt.deepgram"}}
    end

    test "admit passes below the bound" do
      # A live pid whose mailbox is below the bound is admitted; the caller
      # performs the actual send. (The gate itself never calls into the
      # target, so a plain sleeping process is a valid stub here.)
      slow_client = spawn(fn -> Process.sleep(:infinity) end)

      assert :ok = BoundedQueue.admit(slow_client, "stt.deepgram", :outbound_audio, :stt_client)
      refute_receive {:telemetry_event, [:queue, :drop], _, %{name: "stt.deepgram"}}
    end

    test "TTS stream_text is gated by the same bound" do
      slow_client = spawn(fn -> Process.sleep(:infinity) end)
      bound = BoundedQueue.max_for(:tts_client)

      for _ <- 1..bound, do: send(slow_client, :fill)
      wait_for_mailbox(slow_client, bound)

      assert {:error, :queue_overloaded} = CartesiaTTS.stream_text(slow_client, "hello")
      assert {:message_queue_len, ^bound} = Process.info(slow_client, :message_queue_len)

      assert_receive {:telemetry_event, [:queue, :drop], %{count: 1},
                      %{name: "tts.cartesia", direction: :outbound_text}}
    end
  end

  describe "Egress audio_queue (PeerConnectionOwner)" do
    test "sustained send_audio flood keeps the egress queue bounded with drop-oldest" do
      {:ok, owner} = PeerConnectionOwner.start_link(participant_sid: "flood_test")
      chunk = <<0::160*8>>

      for _ <- 1..600, do: PeerConnectionOwner.send_audio(owner, chunk)

      stats = PeerConnectionOwner.get_stats(owner)
      bound = BoundedQueue.max_for(:egress_audio)

      assert stats.audio_queue_len <= bound
      assert stats.audio_dropped > 0

      # Every drop incremented the named counter.
      assert_receive {:telemetry_event, [:queue, :drop], %{count: 1},
                      %{name: "egress.audio", direction: :egress}}

      GenServer.stop(owner)
    end
  end

  describe "SFU inbound slow-subscriber cap" do
    test "drops packets past the 500-message cap and emits sfu.packet_dropped" do
      {:ok, router} = Router.start_link()
      up_track = UpTrack.new("track_flood", "publisher", ssrc: 11111, payload_type: 111)
      assert :ok = Router.register_up_track(router, up_track)

      # Stubbed slow subscriber whose sink mailbox is past the cap.
      slow_subscriber = spawn(fn -> Process.sleep(:infinity) end)
      cap = 500

      for _ <- 1..(cap + 1), do: send(slow_subscriber, :fill)
      wait_for_mailbox(slow_subscriber, cap + 1)

      {:ok, _down_track} = Router.subscribe(router, "slow_sub", "track_flood", slow_subscriber)

      packet =
        <<
          2::2,
          0::1,
          0::1,
          0::4,
          1::1,
          111::7,
          500::16,
          100_000::32,
          11111::32,
          "audio"
        >>

      Router.forward_packet(router, "track_flood", packet)

      assert_receive {:telemetry_event, [:sfu, :packet_dropped], %{count: 1}, metadata}

      assert metadata.reason == :slow_subscriber
      assert metadata.track_sid == "track_flood"
      assert metadata.subscriber_sid == "slow_sub"
      assert metadata.queue_len > cap

      # The dropped packet never reached the subscriber.
      refute_receive {:forwarded_rtp, _, _}
    end
  end

  defp attach_telemetry(event) do
    test_pid = self()
    id = {__MODULE__, event, System.unique_integer([:positive])}

    :telemetry.attach(
      id,
      event,
      fn event, measurements, metadata, _ ->
        send(test_pid, {:telemetry_event, event, measurements, metadata})
      end,
      nil
    )

    id
  end

  defp wait_for_mailbox(pid, expected_len, attempts \\ 100)

  defp wait_for_mailbox(_pid, _expected_len, 0),
    do: flunk("mailbox never reached the expected depth")

  defp wait_for_mailbox(pid, expected_len, attempts) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len >= expected_len ->
        :ok

      _ ->
        Process.sleep(10)
        wait_for_mailbox(pid, expected_len, attempts - 1)
    end
  end
end
