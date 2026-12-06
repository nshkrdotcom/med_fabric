Code.require_file("../../exam/test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Preview.PeerFaultsTest do
  # Recompiles Peer/Feed and observes VM-wide native peers and ports.
  use ExUnit.Case, async: false
  alias ExWebRTC.{PeerConnection, SessionDescription}
  alias MedEx.Wire.FrameV1
  alias MedFabric.Preview.{Capability, Endpoint, Feed, Peer}
  alias MedFabric.SourceBarrier, as: Barrier
  @root Path.expand("../../..", __DIR__)
  @moduletag timeout: 35_000

  setup do
    restart_feed()
    on_exit(fn -> restart_feed() end)

    {:ok, config} =
      MedFabric.Preview.Application.validate_config(Application.fetch_env!(:mf_preview, :listen))

    %{config: config}
  end

  for outcome <- [:same_claims, :revoked, :expired] do
    test "Endpoint accept_media handles #{outcome} during publication", %{config: config} do
      outcome = unquote(outcome)

      with_sources(fn ->
        {receiver, offer} = receiver()
        baseline_peers = MapSet.new(PeerConnection.get_all_running())
        baseline_ports = MapSet.new(Port.list())
        lifetime = outcome_lifetime(outcome)
        grant = grant(config, lifetime)
        {peer, key, ticket} = start_viewer(grant, config)
        monitor = Process.monitor(peer)
        Barrier.arm(:accept_media, peer)
        request = Task.async(fn -> endpoint("offer", grant, %{"sdp" => offer}, config) end)
        assert_receive {:media_barrier, ^peer, :accept_media, acceptance, :before}, 10_000
        publish(grant, 0..15)

        drive_outcome(outcome, %{
          peer: peer,
          acceptance: acceptance,
          request: request,
          receiver: receiver,
          grant: grant,
          key: key,
          ticket: ticket,
          config: config
        })

        Barrier.disarm()
        assert_receive {:DOWN, ^monitor, :process, ^peer, _}, 9_000
        assert Feed.take(key, ticket) == :empty
        assert Feed.reserve(fresh_grant(grant, config), false) == :absent
        await_retired(baseline_peers, baseline_ports, now() + 3_000)
      end)
    end
  end

  defp outcome_lifetime(:expired), do: 6_000
  defp outcome_lifetime(_), do: 25_000

  defp drive_outcome(:same_claims, %{
         peer: peer,
         acceptance: acceptance,
         request: request,
         receiver: receiver,
         grant: grant,
         config: config
       }) do
    Barrier.arm(:grant_write, Process.whereis(Feed))
    send(peer, {:media_continue, acceptance})
    assert_receive {:media_barrier, feed, :grant_write, write, :before}, 1_000
    publish(grant, 16..31)
    send(feed, {:media_continue, write})
    response = Task.await(request, 10_000)
    assert response.status == 200
    answer = JSON.decode!(response.resp_body)
    assert is_binary(answer["sdp"])

    :ok =
      PeerConnection.set_remote_description(receiver, %SessionDescription{
        type: :answer,
        sdp: answer["sdp"]
      })

    assert_receive {:ex_webrtc, ^receiver, {:connection_state_change, :connected}}, 8_000
    Barrier.disarm()
    await_connected(grant, config)
    publish(grant, 32..40)
    assert_receive {:ex_webrtc, ^receiver, {:rtp, _, _, _}}, 3_000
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
  end

  defp drive_outcome(:revoked, %{
         peer: peer,
         acceptance: acceptance,
         request: request,
         grant: grant,
         key: key,
         ticket: ticket
       }) do
    Feed.release(key, ticket)
    assert {:error, :retiring} = Feed.reserve(grant, true)
    send(peer, {:media_continue, acceptance})
    assert Task.await(request, 10_000).status == 403
  end

  defp drive_outcome(:expired, %{
         peer: peer,
         acceptance: acceptance,
         request: request,
         grant: grant,
         config: config
       }) do
    wait_until(grant.deadline + 50)
    assert Task.await(request, 10_000).status == 403
    assert {:error, :retiring} = Feed.reserve(fresh_grant(grant, config), true)
    send(peer, {:media_continue, acceptance})
  end

  defp with_sources(fun) do
    feed_path = Barrier.source("apps/preview/lib/mf_preview/feed.ex", @root)
    peer_path = Barrier.source("apps/preview/lib/mf_preview/peer.ex", @root)
    update_call = "case replace_source(entry, key, pid, grant, source) do"

    feed_patch =
      "case MedFabric.SourceBarrier.before_call(:grant_write, fn -> replace_source(entry, key, pid, grant, source) end) do"

    call = "accept_media(stopped.key, grant, answer, next, deadline)"
    peer_patch = "MedFabric.SourceBarrier.before_call(:accept_media, fn -> #{call} end)"

    Barrier.with_source(Feed, feed_path, [{update_call, feed_patch}], fn ->
      Barrier.with_source(Peer, peer_path, [{call, peer_patch}], fun)
    end)
  end

  defp start_viewer(grant, config) do
    key = Capability.key(grant)
    {:reserved, ticket} = Feed.reserve(grant, true)

    {:ok, peer} =
      DynamicSupervisor.start_child(
        MedFabric.Preview.Peers,
        {Peer, %{grant: grant, ticket: ticket, config: config}}
      )

    :ok = Feed.attach(key, ticket, peer)
    on_exit(fn -> if Process.alive?(peer), do: GenServer.stop(peer, :normal, 10_000) end)
    {peer, key, ticket}
  end

  defp endpoint(operation, grant, body, config) do
    bytes = MedEx.CanonicalJSON.encode(grant.claims)

    token =
      Base.url_encode64(bytes, padding: false) <>
        "." <>
        Base.url_encode64(:crypto.mac(:hmac, :sha256, config[:secret], bytes), padding: false)

    Plug.Test.conn(:post, "/#{operation}", JSON.encode!(Map.put(body, "token", token)))
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> config[:secret])
    |> Plug.Conn.put_req_header("x-acquisition", grant.claims["acquisition"])
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Endpoint.call(config)
  end

  defp receiver do
    {:ok, pc} =
      PeerConnection.start_link(ice_servers: [], audio_codecs: [:opus], video_codecs: [])

    on_exit(fn -> if Process.alive?(pc), do: PeerConnection.stop(pc) end)
    {:ok, _} = PeerConnection.add_transceiver(pc, :audio, direction: :recvonly)
    {:ok, offer} = PeerConnection.create_offer(pc)
    :ok = PeerConnection.set_local_description(pc, offer)
    assert_receive {:ex_webrtc, ^pc, {:ice_gathering_state_change, :complete}}, 6_000
    {pc, PeerConnection.get_local_description(pc).sdp}
  end

  defp publish(grant, samples) do
    for sample <- samples do
      frame = %FrameV1{
        stream_number: 3,
        source_epoch: String.to_integer(grant.claims["source_epoch"]),
        config_epoch: 0,
        sequence: sample,
        first_sample: sample * 960,
        sample_count: 960,
        payload: :binary.copy(<<0>>, 1_920)
      }

      assert :ok == Feed.offer(Capability.source(grant), frame)
    end
  end

  defp grant(config, lifetime) do
    wall = System.system_time(:millisecond)

    claims = %{
      "purpose" => "monitor",
      "acquisition" => "a18-peer-#{System.unique_integer([:positive])}",
      "source_kind" => "device",
      "profile" => "paired_exam",
      "generation" => "1",
      "source_epoch" => "0",
      "descriptor_ref" => String.duplicate("a", 64),
      "viewer" => "viewer",
      "viewer_session" => "session",
      "issued_at_ms" => to_string(wall),
      "expires_at_ms" => to_string(wall + lifetime),
      "nonce" => "initial"
    }

    signed(claims, config)
  end

  defp fresh_grant(old, config) do
    wall = max(System.system_time(:millisecond), old.issued + 1)

    signed(
      Map.merge(old.claims, %{
        "issued_at_ms" => to_string(wall),
        "expires_at_ms" => to_string(wall + 25_000),
        "nonce" => "fresh-#{wall}"
      }),
      config
    )
  end

  defp signed(claims, config) do
    raw = MedEx.CanonicalJSON.encode(claims)

    token =
      Base.url_encode64(raw, padding: false) <>
        "." <>
        Base.url_encode64(:crypto.mac(:hmac, :sha256, config[:secret], raw), padding: false)

    {:ok, grant} =
      Capability.verify(token, claims["acquisition"], config[:secret],
        now_ms: System.system_time(:millisecond),
        mono_ms: System.monotonic_time(:millisecond),
        clock_error_ms: config[:clock_error_ms]
      )

    grant
  end

  defp await_connected(grant, config) do
    Enum.reduce_while(1..200, :ok, fn _, _ ->
      if connected_status?(grant, config) do
        {:halt, :ok}
      else
        Process.sleep(20)
        {:cont, :ok}
      end
    end)
  end

  defp connected_status?(grant, config) do
    case endpoint("status", grant, %{}, config) do
      %{status: 200, resp_body: body} -> JSON.decode!(body)["state"] == "connected"
      _ -> false
    end
  end

  defp await_retired(baseline_peers, baseline_ports, deadline) do
    extra_peers = MapSet.difference(MapSet.new(PeerConnection.get_all_running()), baseline_peers)
    extra_ports = MapSet.difference(MapSet.new(Port.list()), baseline_ports)

    if MapSet.size(extra_peers) == 0 and MapSet.size(extra_ports) == 0 do
      :ok
    else
      assert now() < deadline, "native peer or port leaked after retirement"
      Process.sleep(20)
      await_retired(baseline_peers, baseline_ports, deadline)
    end
  end

  defp wait_until(deadline) do
    remaining = deadline - now()
    if remaining > 0, do: Process.sleep(remaining)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp restart_feed do
    :ok = Supervisor.terminate_child(MedFabric.Preview.Supervisor, Feed)
    {:ok, _} = Supervisor.restart_child(MedFabric.Preview.Supervisor, Feed)
  end
end
