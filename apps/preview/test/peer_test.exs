defmodule MedFabric.Preview.PeerTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias ExWebRTC.{PeerConnection, SessionDescription}
  alias MedEx.Wire.FrameV1
  alias MedFabric.Preview.{Capability, Feed, Peer}
  @secret "synthetic-preview-test-credential-32"

  test "failed negotiation keeps the host log private and releases native resources" do
    {:ok, config} =
      MedFabric.Preview.Application.validate_config(Application.fetch_env!(:mf_preview, :listen))

    grant = grant()
    secret = "synthetic-sdp-secret-7b55019b"
    before_peers = MapSet.new(PeerConnection.get_all_running())
    before_ports = MapSet.new(Port.list())

    on_exit(fn ->
      :ok = Supervisor.terminate_child(MedFabric.Preview.Supervisor, Feed)
      assert {:ok, _} = Supervisor.restart_child(MedFabric.Preview.Supervisor, Feed)
    end)

    log =
      capture_log(fn ->
        offer =
          "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=" <>
            secret <>
            "\r\nt=0 0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=recvonly\r\na=rtpmap:111 opus/48000/2\r\n"

        # This passes the provider's shape check and fails negotiation after a
        # real PeerConnection exists (missing required ICE/DTLS attributes).
        assert {:error, :negotiation_failed} =
                 Peer.action(grant, "offer", %{"sdp" => offer}, config)

        Logger.flush()
      end)

    eventually(fn ->
      MapSet.subset?(MapSet.new(PeerConnection.get_all_running()), before_peers)
    end)

    eventually(fn -> MapSet.subset?(MapSet.new(Port.list()), before_ports) end)
    refute log =~ secret
    refute log =~ "candidate:"
    refute log =~ "v=0"
    # The RTC refusal now carries its observed PC cleanup. Encoder retirement
    # and Feed acknowledgement complete before this known refusal is returned.
    eventually(fn -> Feed.reserve(grant, false) == :absent end)
  end

  test "expired peer startup is a quiet structured refusal with no owner link" do
    grant = %{grant() | deadline: System.monotonic_time(:millisecond) - 1}
    {:links, before_links} = Process.info(self(), :links)

    log =
      capture_log(fn ->
        assert {:error, :expired_authority} =
                 Peer.start_link(%{grant: grant, ticket: make_ref(), config: []})
      end)

    assert {:links, ^before_links} = Process.info(self(), :links)
    refute log =~ "crasher"
  end

  test "real PCM encoder and independent receiver preserve emitted sequence and dropped sample time" do
    {receiver, peer, grant, config} = connect()
    first = 9_600
    feed(grant, first)
    assert_receive {:ex_webrtc, ^receiver, {:rtp, _, _, packet}}, 2_000
    assert packet.sequence_number == 0 and packet.timestamp == 0
    assert byte_size(packet.payload) in 1..1275
    feed(grant, first + 2_880)
    assert_receive {:ex_webrtc, ^receiver, {:rtp, _, _, packet}}, 2_000
    assert packet.sequence_number == 1 and packet.timestamp == 2_880
    %{encoder: encoder} = :sys.get_state(peer)
    ref = Process.monitor(peer)
    Process.exit(encoder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^peer, _}, 2_000
    eventually(fn -> Registry.lookup(MedFabric.Preview.Registry, Capability.key(grant)) == [] end)
    assert Peer.action(grant, "status", %{}, config) == {:error, :disconnected}
  end

  test "suspended established peer cannot resume encoding or sending beyond authority" do
    # A short signed lease exercises the same expiry path without waiting 23 seconds.
    {receiver, peer, grant, _} = connect(7_000)
    feed(grant, 0)
    assert_receive {:ex_webrtc, ^receiver, {:rtp, _, _, _}}, 2_000
    assert System.monotonic_time(:millisecond) < grant.deadline
    :ok = :sys.suspend(peer)
    feed(grant, 960)
    Process.sleep(max(0, grant.deadline - System.monotonic_time(:millisecond) + 25))
    ref = Process.monitor(peer)
    :ok = :sys.resume(peer)
    assert_receive {:DOWN, ^ref, :process, ^peer, :normal}, 2_000
    refute_receive {:ex_webrtc, ^receiver, {:rtp, _, _, _}}, 250
    assert :ets.lookup(:mf_preview_sources, Capability.source(grant)) == []
  end

  test "real receiver survives dropped stale media and signed renewal without packets" do
    {receiver, peer, grant, config} = connect(7_000)
    %{peer: rtc} = :sys.get_state(peer)
    %{pc: pc, expiry: {_, _, deadline}} = :sys.get_state(rtc.pid)
    assert deadline == grant.deadline
    native = Process.monitor(pc)
    viewer = Process.monitor(peer)

    feed(grant, 0)

    assert_receive {:ex_webrtc, ^receiver, {:rtp, _, _, %{sequence_number: 0, timestamp: 0}}},
                   2_000

    :ok = :sys.suspend(peer)

    try do
      feed(grant, 960)
      Process.sleep(350)
    after
      :ok = :sys.resume(peer)
    end

    refute_receive {:ex_webrtc, ^receiver, {:rtp, _, _, _}}, 200
    assert Process.alive?(pc)

    fresh = renew_grant(grant, 8_000)
    assert {:ok, %{"state" => "connected"}} = Peer.action(fresh, "renew", %{}, config)
    assert {:error, :denied} = Peer.action(grant, "renew", %{}, config)
    assert %{expiry: {_, _, renewed}} = :sys.get_state(rtc.pid)
    assert renewed == fresh.deadline and renewed > deadline
    Process.sleep(max(0, deadline - System.monotonic_time(:millisecond) + 25))
    assert Process.alive?(pc)
    assert {:ok, %{"state" => "connected"}} = Peer.action(fresh, "status", %{}, config)

    feed(fresh, 19_200)

    assert_receive {:ex_webrtc, ^receiver,
                    {:rtp, _, _, %{sequence_number: 1, timestamp: 19_200}}},
                   2_000

    assert %{peer: ^rtc} = :sys.get_state(peer)
    assert %{expiry: {_, _, ^renewed}} = :sys.get_state(rtc.pid)

    assert_receive {:DOWN, ^native, :process, ^pc, _},
                   max(100, renewed - System.monotonic_time(:millisecond) + 2_000)

    assert_receive {:DOWN, ^viewer, :process, ^peer, :normal}, 2_000
    assert System.monotonic_time(:millisecond) >= renewed
    assert {:error, :expired} = Feed.reserve(fresh, false)
    current = renew_grant(fresh, 25_000)
    eventually(fn -> Feed.reserve(current, false) == :absent end)
  end

  test "unknown native renewal retires the viewer and quarantines capacity" do
    {_, peer, grant, config} = connect()
    %{peer: rtc} = :sys.get_state(peer)
    %{pc: pc} = :sys.get_state(rtc.pid)
    native = Process.monitor(pc)
    wrapper = Process.monitor(rtc.pid)
    viewer = Process.monitor(peer)

    on_exit(fn ->
      :ok = Supervisor.terminate_child(MedFabric.Preview.Supervisor, Feed)
      assert {:ok, _} = Supervisor.restart_child(MedFabric.Preview.Supervisor, Feed)
    end)

    :ok = :sys.suspend(rtc.pid)
    Process.sleep(5)
    fresh = renew_grant(grant, 25_000)
    assert {:error, :media_outcome_unknown} = Peer.action(fresh, "renew", %{}, config)
    assert_receive {:DOWN, ^wrapper, :process, _, :killed}, 2_000
    assert_receive {:DOWN, ^native, :process, ^pc, _}, 2_000
    assert_receive {:DOWN, ^viewer, :process, ^peer, :normal}, 2_000
    eventually(fn -> Feed.reserve(fresh, true) == {:error, :retiring} end)
  end

  test "explicit close waits for forced RTC cleanup and releases capacity once" do
    {_, peer, grant, config} = connect()
    %{peer: rtc, encoder: encoder} = :sys.get_state(peer)
    pc = :sys.get_state(rtc.pid).pc
    wedge_pc(pc)
    :ok = :sys.suspend(rtc.pid)

    resumer =
      spawn(fn ->
        receive do
          :resume -> :sys.resume(rtc.pid)
        end
      end)

    Process.send_after(resumer, :resume, 1_200)
    refs = for pid <- [peer, rtc.pid, pc, encoder], do: {Process.monitor(pid), pid}
    started = System.monotonic_time(:millisecond)
    assert {:ok, %{"state" => "closed"}} = Peer.action(grant, "close", %{}, config)
    assert System.monotonic_time(:millisecond) - started >= 2_000
    for {ref, pid} <- refs, do: assert_receive({:DOWN, ^ref, :process, ^pid, _}, 1_000)
    eventually(fn -> Feed.reserve(grant, false) == :absent end)
    assert :ets.lookup(:mf_preview_sources, Capability.source(grant)) == []
  end

  test "RTC owner death before close proof keeps Preview native capacity quarantined" do
    {_, peer, grant, config} = connect()
    %{peer: rtc} = :sys.get_state(peer)
    rtc_monitor = Process.monitor(rtc.pid)
    Process.exit(rtc.pid, :kill)
    assert_receive {:DOWN, ^rtc_monitor, :process, _, :killed}, 1_000
    # Closing cannot manufacture the missing PC completion flag from owner death.
    ref = Process.monitor(peer)
    assert {:error, :media_outcome_unknown} = Peer.action(grant, "close", %{}, config)
    assert_receive {:DOWN, ^ref, :process, ^peer, _}, 4_000
    assert {:error, :retiring} = Feed.reserve(grant, true)
    refute match?({:ok, %{"state" => "closed"}}, Peer.action(grant, "close", %{}, config))
    reset_feed_on_exit()
  end

  test "an admitted close outlives the caller grant without freeing an active owner" do
    {_, peer, grant, config} = connect()
    %{peer: rtc} = :sys.get_state(peer)
    pc = :sys.get_state(rtc.pid).pc
    wedge_pc(pc)
    short = %{grant | deadline: System.monotonic_time(:millisecond) + 100}
    assert {:error, :media_outcome_unknown} = Peer.action(short, "close", %{}, config)
    # The request timeout marks retirement; it does not release media capacity.
    assert {:error, :retiring} = Feed.reserve(grant, true)
    ref = Process.monitor(peer)
    assert_receive {:DOWN, ^ref, :process, ^peer, :normal}, 4_000
    eventually(fn -> Feed.reserve(grant, false) == :absent end)
  end

  test "temporary peer shutdown reserves the full close observation allowance" do
    assert Peer.child_spec(%{})[:shutdown] == 9_000
  end

  defp wedge_pc(pc) do
    blocker =
      spawn(fn ->
        :sys.replace_state(
          pc,
          fn state ->
            Process.flag(:trap_exit, true)

            receive do
              :unblock -> state
            end
          end,
          :infinity
        )
      end)

    on_exit(fn -> Process.exit(blocker, :kill) end)

    eventually(fn ->
      match?(
        [{:trap_exit, true}, {:current_function, {__MODULE__, _, _}}],
        Process.info(pc, [:trap_exit, :current_function])
      )
    end)
  end

  defp reset_feed_on_exit do
    on_exit(fn ->
      :ok = Supervisor.terminate_child(MedFabric.Preview.Supervisor, Feed)
      assert {:ok, _} = Supervisor.restart_child(MedFabric.Preview.Supervisor, Feed)
    end)
  end

  defp connect(lifetime_ms \\ 25_000) do
    {:ok, config} =
      MedFabric.Preview.Application.validate_config(Application.fetch_env!(:mf_preview, :listen))

    {:ok, receiver} = PeerConnection.start_link(ice_servers: [])
    on_exit(fn -> if Process.alive?(receiver), do: PeerConnection.stop(receiver) end)
    {:ok, _} = PeerConnection.add_transceiver(receiver, :audio, direction: :recvonly)
    {:ok, offer} = PeerConnection.create_offer(receiver)
    :ok = PeerConnection.set_local_description(receiver, offer)
    assert_receive {:ex_webrtc, ^receiver, {:ice_gathering_state_change, :complete}}, 5_000
    grant = grant(lifetime_ms)

    assert {:ok, %{"sdp" => answer}} =
             Peer.action(
               grant,
               "offer",
               %{"sdp" => PeerConnection.get_local_description(receiver).sdp},
               config
             )

    :ok =
      PeerConnection.set_remote_description(receiver, %SessionDescription{
        type: :answer,
        sdp: answer
      })

    assert_receive {:ex_webrtc, ^receiver, {:connection_state_change, :connected}}, 5_000
    [{peer, _}] = Registry.lookup(MedFabric.Preview.Registry, Capability.key(grant))
    on_exit(fn -> if Process.alive?(peer), do: Process.exit(peer, :kill) end)

    eventually(fn ->
      match?({:ok, %{"state" => "connected"}}, Peer.action(grant, "status", %{}, config))
    end)

    {receiver, peer, grant, config}
  end

  defp feed(grant, sample) do
    pcm =
      for n <- 0..959,
          into: <<>>,
          do: <<trunc(4_000 * :math.sin(2 * :math.pi() * 440 * n / 48_000))::little-signed-16>>

    frame = %FrameV1{
      stream_number: 3,
      source_epoch: 0,
      config_epoch: 0,
      sequence: div(sample, 960),
      first_sample: sample,
      sample_count: 960,
      payload: pcm
    }

    assert :ok = Feed.offer(Capability.source(grant), frame)
  end

  defp grant(lifetime_ms \\ 25_000) do
    now = System.system_time(:millisecond)

    claims = %{
      "purpose" => "monitor",
      "acquisition" => "real-#{System.unique_integer([:positive])}",
      "source_kind" => "device",
      "profile" => "paired_exam",
      "generation" => "1",
      "source_epoch" => "0",
      "descriptor_ref" => String.duplicate("a", 64),
      "viewer" => "viewer",
      "viewer_session" => "session",
      "issued_at_ms" => to_string(now),
      "expires_at_ms" => to_string(now + lifetime_ms),
      "nonce" => "nonce"
    }

    signed_grant(claims, now)
  end

  defp renew_grant(old, lifetime_ms) do
    now = System.system_time(:millisecond)

    claims =
      Map.merge(old.claims, %{
        "issued_at_ms" => to_string(now),
        "expires_at_ms" => to_string(now + lifetime_ms),
        "nonce" => "renewed-nonce"
      })

    signed_grant(claims, now)
  end

  defp signed_grant(claims, now) do
    bytes = MedEx.CanonicalJSON.encode(claims)

    token =
      Base.url_encode64(bytes, padding: false) <>
        "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, @secret, bytes), padding: false)

    {:ok, grant} =
      Capability.verify(token, claims["acquisition"], @secret,
        now_ms: now,
        mono_ms: System.monotonic_time(:millisecond),
        clock_error_ms: 2_000
      )

    grant
  end

  defp eventually(check, remaining \\ 100)

  defp eventually(check, remaining) when remaining > 0,
    do:
      if(check.(),
        do: :ok,
        else:
          (
            Process.sleep(20)
            eventually(check, remaining - 1)
          )
      )

  defp eventually(_, 0), do: flunk("native media peer did not reach expected state")
end
