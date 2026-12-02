# Explicit, isolated VM: mix test test/characterization/peer_faults.exs
# Actual Endpoint, native encoder and RTC receiver. Test-only source barriers
# expose the interleaving; no replacement codec, peer, HTTP result or grant.
Code.require_file("../support/source_barrier.exs", __DIR__)

defmodule MedFabric.Preview.PeerFaults do
  use ExUnit.Case, async: false
  alias ExWebRTC.{PeerConnection, SessionDescription}
  alias MedFabric.MediaSourceBarrier, as: Barrier
  alias MedFabric.Preview.{Capability, Endpoint, Feed, Peer}
  alias MedEx.Wire.FrameV1
  @root Path.expand("../../../..", __DIR__)
  @moduletag timeout: 35_000

  setup do
    restart_feed()
    on_exit(fn -> restart_feed() end)
    {:ok, config} = MedFabric.Preview.Application.validate_config(Application.fetch_env!(:mf_preview, :listen))
    %{config: config}
  end

  for outcome <- [:same_claims, :revoked, :expired] do
    test "Endpoint accept_media handles #{outcome} during publication", %{config: config} do
      with_sources(fn ->
        {receiver, offer} = receiver()
        baseline_peers = MapSet.new(PeerConnection.get_all_running())
        baseline_ports = MapSet.new(Port.list())
        lifetime = if unquote(outcome) == :expired, do: 6_000, else: 25_000
        grant = grant(config, lifetime)
        {peer, key, ticket} = start_viewer(grant, config)
        monitor = Process.monitor(peer)
        Barrier.arm(:accept_media, peer)
        request = Task.async(fn -> endpoint("offer", grant, %{"sdp" => offer}, config) end)
        assert_receive {:media_barrier, ^peer, :accept_media, acceptance, :before}, 10_000
        # The real encoder and PC already exist. These frames race final answer
        # acceptance with precisely the claims already installed by Peer.init.
        publish(grant, 0..15)
        case unquote(outcome) do
          :same_claims ->
            Barrier.arm(:grant_write, Process.whereis(Feed))
            send(peer, {:media_continue, acceptance})
            assert_receive {:media_barrier, feed, :grant_write, write, :before}, 1_000
            publish(grant, 16..31)
            send(feed, {:media_continue, write})
            response = Task.await(request, 10_000)
            assert response.status == 200
            answer = JSON.decode!(response.resp_body)
            assert is_binary(answer["sdp"])
            :ok = PeerConnection.set_remote_description(receiver,
              %SessionDescription{type: :answer, sdp: answer["sdp"]})
            assert_receive {:ex_webrtc, ^receiver, {:connection_state_change, :connected}}, 8_000
            Barrier.disarm()
            await_connected(grant, config)
            publish(grant, 32..40)
            assert_receive {:ex_webrtc, ^receiver, {:rtp, _, _, _}}, 3_000
            # A genuinely fresh signed renewal is a changed-claims update. It
            # must remain usable under the same active publication workload.
            renewed = fresh_grant(grant, config)
            Barrier.arm(:grant_write, Process.whereis(Feed))
            renewal = Task.async(fn -> endpoint("renew", renewed, %{}, config) end)
            assert_receive {:media_barrier, feed, :grant_write, write, :before}, 1_000
            publish(grant, 41..47)
            send(feed, {:media_continue, write})
            assert Task.await(renewal, 3_000).status == 200
            Barrier.disarm()
            publish(renewed, 48..55)
            assert_receive {:ex_webrtc, ^receiver, {:rtp, _, _, _}}, 3_000
            assert endpoint("close", renewed, %{}, config).status == 200
          :revoked ->
            Feed.release(key, ticket)
            assert {:error, :retiring} = Feed.reserve(grant, true)
            send(peer, {:media_continue, acceptance})
            assert Task.await(request, 10_000).status == 403
          :expired ->
            wait_until(grant.deadline + 50)
            assert Task.await(request, 10_000).status == 403
            # Expiry can end the caller wait. It does not free acquired media.
            assert {:error, :retiring} = Feed.reserve(fresh_grant(grant, config), true)
            send(peer, {:media_continue, acceptance})
        end
        Barrier.disarm()
        assert_receive {:DOWN, ^monitor, :process, ^peer, _}, 9_000
        assert Feed.take(key, ticket) == :empty
        assert Feed.reserve(fresh_grant(grant, config), false) == :absent
        await_retired(baseline_peers, baseline_ports, now() + 3_000)
        Barrier.record("endpoint_accept_#{unquote(outcome)}", %{peer_down: true,
          registration_released: true, native_peer_and_port_delta: 0,
          answer_published: unquote(outcome) == :same_claims})
      end)
    end
  end

  defp with_sources(fun) do
    feed_path = Barrier.source("apps/preview/lib/mf_preview/feed.ex", @root)
    peer_path = Barrier.source("apps/preview/lib/mf_preview/peer.ex", @root)
    insert = ":ets.insert(@table, {{:peer, key}, ticket, pid, grant})"
    feed_patch = "MedFabric.MediaSourceBarrier.before_call(:grant_write, fn -> #{insert} end)"
    source = File.read!(peer_path)
    call = if String.contains?(source, "accept_media(stopped.key, grant, answer, next, deadline)"),
      do: "accept_media(stopped.key, grant, answer, next, deadline)",
      else: "accept_media(stopped.key, grant, answer, next)"
    peer_patch = "MedFabric.MediaSourceBarrier.before_call(:accept_media, fn -> #{call} end)"
    Barrier.with_source(Feed, feed_path, [{insert, feed_patch}], fn ->
      Barrier.with_source(Peer, peer_path, [{call, peer_patch}], fun)
    end)
  end

  defp start_viewer(grant, config) do
    key = Capability.key(grant)
    {:reserved, ticket} = Feed.reserve(grant, true)
    {:ok, peer} = DynamicSupervisor.start_child(MedFabric.Preview.Peers,
      {Peer, %{grant: grant, ticket: ticket, config: config}})
    :ok = Feed.attach(key, ticket, peer)
    on_exit(fn -> if Process.alive?(peer), do: Process.exit(peer, :kill) end)
    {peer, key, ticket}
  end

  defp endpoint(operation, grant, body, config) do
    bytes = MedEx.CanonicalJSON.encode(grant.claims)
    token = Base.url_encode64(bytes, padding: false) <> "." <>
      Base.url_encode64(:crypto.mac(:hmac, :sha256, config[:secret], bytes), padding: false)
    Plug.Test.conn(:post, "/#{operation}", JSON.encode!(Map.put(body, "token", token)))
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> config[:secret])
    |> Plug.Conn.put_req_header("x-acquisition", grant.claims["acquisition"])
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Endpoint.call(config)
  end

  defp receiver do
    {:ok, pc} = PeerConnection.start_link(ice_servers: [], audio_codecs: [:opus], video_codecs: [])
    on_exit(fn -> if Process.alive?(pc), do: PeerConnection.stop(pc) end)
    {:ok, _} = PeerConnection.add_transceiver(pc, :audio, direction: :recvonly)
    {:ok, offer} = PeerConnection.create_offer(pc)
    :ok = PeerConnection.set_local_description(pc, offer)
    assert_receive {:ex_webrtc, ^pc, {:ice_gathering_state_change, :complete}}, 6_000
    {pc, PeerConnection.get_local_description(pc).sdp}
  end

  defp publish(grant, samples) do
    for sample <- samples do
      frame = %FrameV1{stream_number: 3, source_epoch: String.to_integer(grant.claims["source_epoch"]),
        config_epoch: 0, sequence: sample, first_sample: sample * 960,
        sample_count: 960, payload: :binary.copy(<<0>>, 1_920)}
      assert :ok == Feed.offer(Capability.source(grant), frame)
    end
  end

  defp grant(config, lifetime) do
    wall = System.system_time(:millisecond)
    claims = %{"purpose" => "monitor", "acquisition" => "a18-peer-#{System.unique_integer([:positive])}",
      "source_kind" => "device", "profile" => "paired_exam", "generation" => "1", "source_epoch" => "0",
      "descriptor_ref" => String.duplicate("a", 64), "viewer" => "viewer", "viewer_session" => "session",
      "issued_at_ms" => to_string(wall), "expires_at_ms" => to_string(wall + lifetime), "nonce" => "initial"}
    signed(claims, config)
  end

  defp fresh_grant(old, config) do
    wall = max(System.system_time(:millisecond), old.issued + 1)
    signed(Map.merge(old.claims, %{"issued_at_ms" => to_string(wall),
      "expires_at_ms" => to_string(wall + 25_000), "nonce" => "fresh-#{wall}"}), config)
  end

  defp signed(claims, config) do
    raw = MedEx.CanonicalJSON.encode(claims)
    token = Base.url_encode64(raw, padding: false) <> "." <>
      Base.url_encode64(:crypto.mac(:hmac, :sha256, config[:secret], raw), padding: false)
    {:ok, grant} = Capability.verify(token, claims["acquisition"], config[:secret],
      now_ms: System.system_time(:millisecond), mono_ms: System.monotonic_time(:millisecond),
      clock_error_ms: config[:clock_error_ms])
    grant
  end

  defp await_connected(grant, config, attempts \\ 100)
  defp await_connected(_, _, 0), do: flunk("negotiated Peer never became connected")
  defp await_connected(grant, config, attempts) do
    case Peer.action(grant, "status", %{}, config) do
      {:ok, %{"state" => "connected"}} -> :ok
      _ -> Process.sleep(20); await_connected(grant, config, attempts - 1)
    end
  end

  defp wait_until(deadline) do
    remaining = deadline - now()
    if remaining > 0, do: Process.sleep(remaining)
  end

  defp await_retired(peers, ports, deadline) do
    gone = MapSet.subset?(MapSet.new(PeerConnection.get_all_running()), peers) and
      MapSet.subset?(MapSet.new(Port.list()), ports)
    unless gone do
      assert now() < deadline, "native PeerConnection or Port survived acknowledged cleanup"
      Process.sleep(20)
      await_retired(peers, ports, deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp restart_feed do
    :ok = Supervisor.terminate_child(MedFabric.Preview.Supervisor, Feed)
    {:ok, _} = Supervisor.restart_child(MedFabric.Preview.Supervisor, Feed)
  end
end
