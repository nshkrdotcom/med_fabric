# Test-only owner for the standalone Preview browser lane. Loaded by the owning
# project's Mix, including a detached installed consumer, never by the product.
path = System.fetch_env!("MF_PREVIEW_FIXTURE_INPUT")
true = Path.type(path) == :absolute
%File.Stat{type: :regular, mode: mode} = File.lstat!(path)
true = :erlang.band(mode, 0o077) == 0
config = path |> File.read!() |> JSON.decode!()
policy = if config["relay"], do: :relay, else: :all
Application.load(:mf_preview)

Application.put_env(:mf_preview, :listen,
  port: config["port"],
  secret: config["secret"],
  trusted_clock: true,
  clock_error_ms: 2_000,
  max_peers: 4,
  max_source_peers: 2,
  ice_servers: config["ice_servers"],
  ice_transport_policy: policy
)

{:ok, _} = Application.ensure_all_started(:mf_preview)
# Warm ERTS's singleton :inet_gethost_native worker before recording baseline ports so
# the first TURN host lookup does not appear as a leaked media/socket port after close.
_ = :inet.gethostbyname(~c"localhost")
baseline_ports = MapSet.new(Port.list())
baseline_peers = MapSet.new(ExWebRTC.PeerConnection.get_all_running())

versions =
  Map.new([:mf_preview, :med_ex, :med_ex_opus, :med_ex_rtc, :ex_webrtc, :ex_rtp], fn app ->
    {app, to_string(Application.spec(app, :vsn))}
  end)

IO.puts("PREVIEW_FIXTURE_READY " <> JSON.encode!(%{port: config["port"], versions: versions}))

drain_down = fn drain_down, pending ->
  receive do
    {:DOWN, reference, :process, pid, _} ->
      next =
        if Map.get(pending, reference) == pid, do: Map.delete(pending, reference), else: pending

      drain_down.(drain_down, next)
  after
    0 -> pending
  end
end

loop = fn loop, tracked, pending ->
  case IO.gets("") do
    "snapshot\n" ->
      peers =
        MapSet.difference(MapSet.new(ExWebRTC.PeerConnection.get_all_running()), baseline_peers)

      media =
        Enum.flat_map(peers, fn pc ->
          # Pinned ExWebRTC0.18.0 starts these exact linked transport processes.
          state = :sys.get_state(pc)
          [pc, Map.fetch!(state, :ice_pid), Map.fetch!(state, :dtls_transport)]
        end)

      {tracked, pending} =
        Enum.reduce(media, {tracked, pending}, fn pid, {seen, refs} ->
          if MapSet.member?(seen, pid),
            do: {seen, refs},
            else: {MapSet.put(seen, pid), Map.put(refs, Process.monitor(pid), pid)}
        end)

      pending = drain_down.(drain_down, pending)
      entries = :sys.get_state(MedFabric.Preview.Feed).entries

      IO.puts(
        "PREVIEW_FIXTURE_SNAPSHOT " <>
          JSON.encode!(%{
            native_peers: MapSet.size(peers),
            native_pending_down: map_size(pending),
            ports: MapSet.size(MapSet.difference(MapSet.new(Port.list()), baseline_ports)),
            viewers: DynamicSupervisor.count_children(MedFabric.Preview.Peers).active,
            reservations: map_size(entries)
          })
      )

      loop.(loop, tracked, pending)

    "stop\n" ->
      :ok = Application.stop(:mf_preview)
      IO.puts("PREVIEW_FIXTURE_STOPPED")

    :eof ->
      Application.stop(:mf_preview)

    _ ->
      loop.(loop, tracked, pending)
  end
end

loop.(loop, MapSet.new(), %{})
