defmodule MedFabric.Preview.FeedTest do
  use ExUnit.Case, async: false
  alias MedEx.Wire.FrameV1
  alias MedFabric.Preview.{Application, Capability, Endpoint, Feed, Peer}
  @secret "synthetic-preview-test-credential-32"

  setup do
    {:ok, config} =
      Application.validate_config(Elixir.Application.fetch_env!(:mf_preview, :listen))

    {:ok, config: config}
  end

  test "private monitor frames require all source identities and never retain listenerless frames",
       %{config: config} do
    {:ok, bytes} =
      FrameV1.encode(%FrameV1{
        stream_number: 3,
        source_epoch: 0,
        config_epoch: 1,
        sequence: 0,
        first_sample: 0,
        sample_count: 960,
        payload: :binary.copy(<<0>>, 1920)
      })

    request =
      Plug.Test.conn(:post, "/feed", bytes) |> Plug.Conn.put_req_header("x-acquisition", "acq")

    assert Endpoint.call(request, config).status == 403

    signed =
      request
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> @secret)
      |> Plug.Conn.put_req_header("x-generation", "1")
      |> Plug.Conn.put_req_header("x-source-kind", "device")
      |> Plug.Conn.put_req_header("x-profile", "paired_exam")
      |> Plug.Conn.put_req_header("x-source-epoch", "0")
      |> Plug.Conn.put_req_header("x-descriptor-ref", String.duplicate("a", 64))

    assert Endpoint.call(signed, config).status == 200

    assert Enum.all?(
             :ets.match_object(:mf_preview_feed, {{:peer, :_}, :_, :_, :_, :_, :_, :_}),
             &(elem(&1, 5) == nil)
           )

    assert Endpoint.call(Plug.Conn.put_req_header(signed, "x-generation", "01"), config).status ==
             403
  end

  test "owner resource reservations are finite and crash cleanup removes slots", %{config: config} do
    grant = grant("viewer", "session")
    {:reserved, ticket} = Feed.reserve(grant, true)

    {:ok, peer} =
      DynamicSupervisor.start_child(
        MedFabric.Preview.Peers,
        {Peer, %{grant: grant, ticket: ticket, config: config}}
      )

    assert :ok = Feed.attach(Capability.key(grant), ticket, peer)
    assert {:ok, ^peer} = Feed.reserve(grant, true)
    other = grant("other", "session")
    assert {:reserved, second} = Feed.reserve(other, true)
    assert {:error, :capacity} = Feed.reserve(grant("third", "session"), true)
    Feed.release(Capability.key(other), second)
    ref = Process.monitor(peer)
    Process.exit(peer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^peer, :killed}
    # The Feed owner consumes the same DOWN before its next synchronous request.
    eventually(fn -> Feed.reserve(grant, false) == :absent end)
    assert :ets.lookup(:mf_preview_feed, {:peer, Capability.key(grant)}) == []
  end

  test "suspended peer resumes past authority expiry without allocating native media", %{
    config: config
  } do
    grant = %{grant("expired", "session") | deadline: System.monotonic_time(:millisecond) + 30}
    {:reserved, ticket} = Feed.reserve(grant, true)

    {:ok, peer} =
      DynamicSupervisor.start_child(
        MedFabric.Preview.Peers,
        {Peer, %{grant: grant, ticket: ticket, config: config}}
      )

    assert :ok = Feed.attach(Capability.key(grant), ticket, peer)
    :ok = :sys.suspend(peer)
    ref = Process.monitor(peer)
    Process.sleep(40)
    :ok = :sys.resume(peer)
    assert_receive {:DOWN, ^ref, :process, ^peer, :normal}, 1000
  end

  test "untrusted clock and invalid listener configuration fail before child startup" do
    assert {:error, :invalid_preview_configuration} =
             Application.validate_config(port: 0, secret: @secret)

    assert {:error, _} =
             Application.validate_config(port: 0, secret: "short", trusted_clock: true)

    assert {:error, _} = Application.validate_config([:invalid])

    assert {:error, _} =
             Application.validate_config(
               port: 0,
               secret: @secret,
               secret: @secret,
               trusted_clock: true
             )

    assert {:error, _} =
             Application.validate_config(
               port: 0,
               secret: @secret,
               trusted_clock: true,
               ice_servers: [%{"urls" => ["https://remote.invalid"]}]
             )

    assert {:error, _} =
             Application.validate_config(
               port: 0,
               secret: @secret,
               trusted_clock: true,
               ice_transport_policy: :relay,
               ice_servers: []
             )
  end

  test "one request slot per viewer and finite global budget are released exactly once", %{
    config: _config
  } do
    # A prior test can intentionally quarantine a request until restart.
    :ok = Supervisor.terminate_child(MedFabric.Preview.Supervisor, Feed)
    assert {:ok, _} = Supervisor.restart_child(MedFabric.Preview.Supervisor, Feed)

    token = make_ref()
    key = {"budget", "viewer", "session"}
    assert Feed.enter(key, token)
    refute Feed.enter(key, make_ref())

    assert :ok = Feed.leave(key, make_ref())
    refute Feed.enter(key, make_ref())
    assert :ok = Feed.leave(key, token)
    assert :ok = Feed.leave(key, token)
    assert Feed.enter(key, token)
    assert :ok = Feed.leave(key, token)

    slots =
      for n <- 1..4, do: {{"global", "viewer-#{n}", "session"}, make_ref()}

    try do
      for {id, ref} <- slots, do: assert(Feed.enter(id, ref))
      refute Feed.enter({"global", "overflow", "session"}, make_ref())
    after
      for {id, ref} <- slots, do: Feed.leave(id, ref)
    end
  end

  test "a timed-out signaling request cannot reserve capacity after its caller continues" do
    key = {"late", "viewer", "session"}
    :ok = :sys.suspend(Feed)

    try do
      refute Feed.enter(key, make_ref())
    after
      :ok = :sys.resume(Feed)
    end

    token = make_ref()
    assert Feed.enter(key, token)
    assert :ok = Feed.leave(key, token)
  end

  test "latest slots retain full source identity across peer replacement", %{config: config} do
    grant = grant("generation", "session")
    {:reserved, ticket} = Feed.reserve(grant, true)

    {:ok, peer} =
      DynamicSupervisor.start_child(
        MedFabric.Preview.Peers,
        {Peer, %{grant: grant, ticket: ticket, config: config}}
      )

    :ok = Feed.attach(Capability.key(grant), ticket, peer)
    :ok = :sys.suspend(peer)
    source = Capability.source(grant)

    frame = %FrameV1{
      stream_number: 3,
      source_epoch: 0,
      config_epoch: 0,
      sequence: 0,
      first_sample: 0,
      sample_count: 960,
      payload: :binary.copy(<<0>>, 1920)
    }

    assert :ok = Feed.offer(source, frame)
    assert {:ok, _, ^source, _, ^frame} = Feed.take(Capability.key(grant), ticket)
    assert :ok = Feed.offer(Map.put(source, "generation", "2"), frame)
    assert :empty = Feed.take(Capability.key(grant), ticket)
    Process.exit(peer, :kill)
  end

  test "one exact source wake survives replacement and stale tickets cannot remove it" do
    authority = grant("coalesced", "session")
    key = Capability.key(authority)
    source = Capability.source(authority)
    {:reserved, ticket} = Feed.reserve(authority, true)
    :ok = Feed.attach(key, ticket, self())
    :ok = Feed.update(key, ticket, self(), authority)

    frame = %FrameV1{
      stream_number: 3,
      source_epoch: 0,
      config_epoch: 0,
      sequence: 0,
      first_sample: 0,
      sample_count: 960,
      payload: :binary.copy(<<0>>, 1920)
    }

    for q <- 0..9, do: Feed.offer(source, %{frame | sequence: q, first_sample: q * 960})
    assert_receive {:preview_ready, ^ticket}
    refute_receive {:preview_ready, ^ticket}, 10
    Feed.release(key, make_ref())
    assert {:ok, _, ^source, _, %{sequence: 9}} = Feed.take(key, ticket)
    :ok = Feed.offer(source, %{frame | sequence: 10, first_sample: 9600})
    assert_receive {:preview_ready, ^ticket}
    assert {:ok, _, ^source, _, %{sequence: 10}} = Feed.take(key, ticket)
    Feed.release(key, ticket)
    eventually(fn -> Feed.reserve(authority, false) == :absent end)
    assert :ets.lookup(:mf_preview_sources, source) == []
  end

  test "timed out negotiation retains its request and peer reservation until cleanup is acknowledged" do
    authority = grant("cleanup", "session")
    key = Capability.key(authority)
    {:reserved, ticket} = Feed.reserve(authority, true)
    :ok = Feed.attach(key, ticket, self())
    :ok = Feed.update(key, ticket, self(), authority)
    token = make_ref()
    assert Feed.enter(key, token)
    :ok = Feed.bind_request(key, token, self())
    :ok = Feed.media_active(key, ticket)
    :ok = Feed.retire_request(key, token, self())
    assert {:error, :retiring} = Feed.reserve(authority, true)
    refute Feed.enter(key, make_ref())
    :ok = Feed.media_quiescent(key, ticket, 1_000)
    Feed.release(key, ticket)
    eventually(fn -> Feed.reserve(authority, false) == :absent end)
    assert Feed.enter(key, token)
    Feed.leave(key, token)
  end

  defp grant(viewer, session) do
    now = System.system_time(:millisecond)

    claims = %{
      "purpose" => "monitor",
      "acquisition" => "acq",
      "source_kind" => "device",
      "profile" => "paired_exam",
      "generation" => "1",
      "source_epoch" => "0",
      "descriptor_ref" => String.duplicate("a", 64),
      "viewer" => viewer,
      "viewer_session" => session,
      "issued_at_ms" => to_string(now),
      "expires_at_ms" => to_string(now + 25_000),
      "nonce" => "nonce"
    }

    payload = MedEx.CanonicalJSON.encode(claims)

    token =
      Base.url_encode64(payload, padding: false) <>
        "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, @secret, payload), padding: false)

    {:ok, grant} =
      Capability.verify(token, "acq", @secret,
        now_ms: now,
        mono_ms: System.monotonic_time(:millisecond),
        clock_error_ms: 2_000
      )

    grant
  end

  defp eventually(check, remaining \\ 100)

  defp eventually(check, remaining) when remaining > 0 do
    if check.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          eventually(check, remaining - 1)
        )
  end

  defp eventually(_, 0), do: flunk("peer cleanup did not complete")
end
