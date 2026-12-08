defmodule MedFabric.Handheld.SessionCleanupTest do
  use ExUnit.Case, async: true
  alias MedFabric.Handheld.{Diagnostics, Paired, Session, Transport}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-session-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{tmp_dir: root}
  end

  test "interruption reporting retains nested failure codes without private call arguments" do
    secret = "private-call-argument"
    cause = {:error, {:resume_deadline, {:error, {:authority_expired, {:timeout, secret}}}}}

    assert %{"status" => "interrupted", "manifest_digest" => nil, "failure" => reason} =
             Diagnostics.outcome(cause)

    assert reason =~ "resume_deadline"
    assert reason =~ "authority_expired"
    assert reason =~ "timeout"
    refute reason =~ secret
  end

  test "late reconnect uses the renewed lease and never exceeds the session ceiling" do
    hub = :ets.new(:session_deadline_test, [:set])
    session_deadline = 180_000
    :ets.insert(hub, {:production_deadline, 30_000})
    assert Session.reconnect_deadline(hub, session_deadline) == 30_000

    # After 98 seconds of capture, the original lease is long past; the last
    # authenticated heartbeat has supplied a fresh 30-second budget.
    now = 98_000
    :ets.insert(hub, {:production_deadline, 127_000})
    assert Session.reconnect_deadline(hub, session_deadline) - now == 29_000

    # Losing the live binding cannot erase or extend the last production lease.
    :ets.delete(hub, :authority)
    assert Session.reconnect_deadline(hub, session_deadline) == 127_000
    assert Session.reconnect_deadline(hub, session_deadline) < 128_000

    :ets.insert(hub, {:production_deadline, 190_000})
    assert Session.reconnect_deadline(hub, session_deadline) == session_deadline

    :ets.insert(hub, [{:production_deadline, 127_000}, {:finalization_only, true}])
    assert Session.reconnect_deadline(hub, session_deadline) == session_deadline
  end

  test "a dead transport pid is not positive connection retirement" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert catch_throw(Transport.close({pid, make_ref()})) == :connection_retirement_unconfirmed
  end

  test "event receive classifies an explicit host denial consistently" do
    ref = make_ref()
    send(self(), {:gun_ws, self(), ref, {:text, "acquisition_request_denied"}})
    assert {:error, :denied} = Transport.recv_event({self(), ref}, self(), make_ref(), 0)
  end

  test "session dimensions reject clean completion before drain and invalidate authority on disconnect" do
    initial = %{phase: :disconnected, binding: nil, authority_deadline: nil, stopped: false}
    assert {:ok, resuming} = Session.transition(initial, :resume, 0)
    assert {:error, _} = Session.transition(resuming, {:admitted, %{}, 0, "capturing"}, 1)

    assert {:ok, active} =
             Session.transition(
               resuming,
               {:admitted, %{"connection" => "current"}, 100, "capturing"},
               1
             )

    assert {:error, _} = Session.transition(active, {:sealed, String.duplicate("a", 64)}, 2)
    assert {:ok, lost} = Session.transition(active, :transport_lost, 2)
    assert lost.phase == :disconnected and lost.binding == nil and lost.authority_deadline == nil
    assert {:ok, draining} = Session.transition(active, :source_stopped, 2)
    assert {:ok, finalizing} = Session.transition(draining, :durably_drained, 3)

    assert {:ok, complete} =
             Session.transition(finalizing, {:sealed, String.duplicate("a", 64)}, 4)

    assert complete.phase == :complete
  end

  test "every authenticated frozen phase bypasses capture and carries no source authority" do
    initial = %{phase: :disconnected, binding: nil, authority_deadline: nil, stopped: false}

    binding = %{
      "acquisition" => "acq",
      "profile" => "paired_exam",
      "generation" => "2",
      "connection" => "successor"
    }

    for phase <- ~w(settlement_pending finalizing sealed verification_blocked integrity_blocked) do
      assert {:ok, state} = Session.transition(initial, {:admitted, binding, 100, phase}, 1)
      assert state.phase == :finalizing and state.stopped == true
      assert state.binding == binding and state.authority_deadline == nil
      assert {:ok, {:finalize, fields}} = Session.admission_plan("paired_exam", phase, :unknown)
      assert fields == %{}
      assert {:error, :invalid_session_transition} = Session.transition(state, :source_stopped, 2)

      assert {:ok, complete} =
               Session.transition(state, {:sealed, String.duplicate("a", 64)}, 200)

      assert complete.phase == :complete
    end

    assert {:ok, :capture} = Session.admission_plan("paired_exam", "capturing", :unknown)

    assert {:error, :invalid_admission_phase} =
             Session.admission_plan("paired_exam", "reserved", :unknown)
  end

  test "frozen PLX polls preserve the original inventory and never replace missing evidence with empty",
       %{tmp_dir: root} do
    inventory = [["event-1", String.duplicate("a", 64)], ["event-2", String.duplicate("b", 64)]]
    path = Path.join(root, "inventory.json")
    File.mkdir!(Path.join(root, "events"))
    seal = Path.join([root, "events", "seal.json"])
    raw_event = Path.join([root, "events", "0.rec"])
    File.write!(raw_event, "retained-local-evidence")
    assert {:error, :final_inventory_missing} = Session.final_inventory(root)

    for phase <- ~w(settlement_pending finalizing sealed verification_blocked integrity_blocked) do
      assert {:error, :invalid_final_inventory} =
               Session.admission_plan("plx_spot_check", phase, :unknown)

      assert {:ok, {:finalize, fields}} =
               Session.admission_plan("plx_spot_check", phase, inventory)

      assert fields == %{"count" => "2", "digest" => MedEx.Serialization.digest(inventory)}
      assert {:ok, {:finalize, empty}} = Session.admission_plan("plx_spot_check", phase, [])
      assert empty == %{"count" => "0", "digest" => MedEx.Serialization.digest([])}
    end

    bytes = JSON.encode!(inventory)
    File.write!(path, bytes)
    assert {:ok, ^inventory} = Session.final_inventory(root)
    File.write!(seal, bytes)
    assert {:ok, ^inventory} = Session.final_inventory(root)
    File.rm!(path)
    assert {:ok, ^inventory} = Session.final_inventory(root)
    File.write!(path, JSON.encode!(Enum.reverse(inventory)))
    assert {:error, :final_inventory_conflict} = Session.final_inventory(root)
    File.write!(path, bytes)
    assert File.read!(seal) == bytes
    assert File.read!(raw_event) == "retained-local-evidence"

    for invalid <- [
          nil,
          %{},
          [["duplicate", String.duplicate("a", 64)], ["duplicate", String.duplicate("b", 64)]],
          [["event", "not-a-digest"]]
        ] do
      assert {:error, :invalid_final_inventory} =
               Session.admission_plan("plx_spot_check", "finalizing", invalid)
    end
  end

  test "a paired stream open with expired or superseded authority never starts transport" do
    hub = :ets.new(:stream_authority, [:set])
    config = %{"hub" => hub}
    admission = %{"binding" => %{"connection" => "old"}}
    now = System.monotonic_time(:millisecond)

    for {connection, deadline} <- [{"old", now}, {"successor", now + 30_000}] do
      :ets.insert(hub, {:authority, %{"connection" => connection}, deadline})

      assert {:error, {:stream_open, :authority_expired}} =
               Paired.upload(config, nil, admission, "audio", %{}, now + 6_000)
    end
  end

  test "actual source descriptors preflight through current SDK limits and bounded wire envelopes" do
    config = %{
      "device" => "device",
      "encounter" => "exam",
      "acquisition" => "acq",
      "boot" => "boot",
      "profile" => "paired_exam",
      "seed" => 1
    }

    for variant <- [false, true] do
      selected = Map.put(config, "variant", variant)
      sources = Paired.sources(selected)
      assert :ok = Session.preflight(selected, sources)

      assert :ok =
               Session.preflight(
                 Map.put(selected, "spool_limits", %{"audio" => 1_100_000}),
                 sources
               )

      assert {:error, _} = Session.preflight(Map.put(selected, "max_credit_bytes", 1), sources)

      assert {:error, _} =
               Session.preflight(
                 Map.put(selected, "spool_limits", %{"audio" => 1_048_576}),
                 sources
               )
    end

    assert :ok = Session.preflight(Map.put(config, "profile", "plx_spot_check"), %{})
  end

  test "invalid credential configuration creates no owners or spool evidence", %{tmp_dir: root} do
    config = %{
      "device" => "device",
      "encounter" => "exam",
      "acquisition" => "acq",
      "spool_root" => root,
      "server" => "wss://localhost:443",
      "credential_file" => Path.join(root, "absent")
    }

    before = links()

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

    assert links() == before
    refute File.exists?(Path.join(root, "acq"))

    assert {:error, :invalid_transport_configuration} =
             Transport.validate_config(%{config | "server" => "ws://localhost"})
  end

  test "namespace incompatibility is refused without network or mutation", %{tmp_dir: root} do
    credential = Path.join(root, "credential")
    File.write!(credential, String.duplicate("x", 32))
    spool = Path.join(root, "acq")
    File.mkdir_p!(spool)
    File.chmod!(spool, 0o700)
    bytes = "{\"revision\":1}"
    File.write!(Path.join(spool, "identity.json"), bytes)

    config = %{
      "device" => "device",
      "encounter" => "exam",
      "acquisition" => "acq",
      "spool_root" => root,
      "server" => "wss://localhost:443",
      "credential_file" => credential
    }

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

    assert File.read!(Path.join(spool, "identity.json")) == bytes
  end

  test "invalid persisted identity or source marker is refused before admission or mutation",
       %{tmp_dir: root} do
    credential = Path.join(root, "credential")
    File.write!(credential, String.duplicate("x", 32))
    spool = Path.join(root, "acq")
    File.mkdir_p!(spool)
    File.chmod!(spool, 0o700)

    File.write!(
      Path.join(spool, "namespace.json"),
      JSON.encode!(%{"schema" => "mf_handheld.spool", "revision" => 3})
    )

    marker = JSON.encode!(%{"boot" => "boot-1", "acquisition" => "acq", "api_revision" => 3})
    File.write!(Path.join(spool, "source_started.json"), marker)

    config = %{
      "device" => "device",
      "encounter" => "exam",
      "acquisition" => "acq",
      "spool_root" => root,
      "server" => "wss://localhost:443",
      "credential_file" => credential
    }

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

    refute File.exists?(Path.join(spool, "identity.json"))

    wrong_identity =
      JSON.encode!(%{
        "encounter" => "exam",
        "device" => "device",
        "acquisition" => "acq",
        "profile" => "plx_spot_check",
        "boot" => "boot-other",
        "origin_us" => 123_456,
        "api_revision" => 3
      })

    File.write!(Path.join(spool, "identity.json"), wrong_identity)

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

    assert File.read!(Path.join(spool, "identity.json")) == wrong_identity
    assert File.read!(Path.join(spool, "source_started.json")) == marker

    identity_path = Path.join(spool, "identity.json")
    marker_path = Path.join(spool, "source_started.json")
    identity = JSON.decode!(wrong_identity) |> Map.put("boot", "boot-1")
    File.write!(identity_path, JSON.encode!(identity))
    File.write!(marker_path, "null")

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

    assert File.read!(marker_path) == "null"
    File.rm!(marker_path)
    File.ln_s!("absent-marker", marker_path)

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

    assert File.read_link!(marker_path) == "absent-marker"
    assert File.read!(identity_path) == JSON.encode!(identity)
    assert File.regular?(Path.join(spool, "spool.lock"))
    File.rm!(marker_path)

    for invalid <- [
          nil,
          Map.put(identity, "server", "ws://localhost"),
          Map.put(identity, "api_revision", 3.0)
        ] do
      bytes = JSON.encode!(invalid)
      File.write!(identity_path, bytes)

      assert catch_exit(Session.run(config, "plx_spot_check")) ==
               {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

      assert File.read!(identity_path) == bytes
      assert Enum.sort(File.ls!(spool)) == ["identity.json", "namespace.json", "spool.lock"]
    end
  end

  test "failed first hello preserves the exact prepared boot without starting a source", %{
    tmp_dir: root
  } do
    credential = Path.join(root, "credential")
    File.write!(credential, String.duplicate("x", 32))
    # Hold a loopback port open without accepting/TLS. No external network.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, {_, port}} = :inet.sockname(listener)

    config = %{
      "device" => "device",
      "encounter" => "exam",
      "acquisition" => "acq",
      "spool_root" => root,
      "server" => "wss://127.0.0.1:#{port}",
      "credential_file" => credential
    }

    spool = Path.join(root, "acq")

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, ArgumentError}}

    bytes = File.read!(Path.join(spool, "identity.json"))
    assert %{"boot" => boot, "descriptor_digest" => _} = JSON.decode!(bytes)
    assert is_binary(boot)
    refute File.exists?(Path.join(spool, "source_started.json"))
    refute File.exists?(Path.join(spool, "events"))

    assert catch_exit(Session.run(config, "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, ArgumentError}}

    assert File.read!(Path.join(spool, "identity.json")) == bytes

    assert catch_exit(Session.run(Map.put(config, "seed", 2), "plx_spot_check")) ==
             {:shutdown, {:handheld_failure, MedFabric.Handheld.Diagnostics.PermanentError}}

    assert File.read!(Path.join(spool, "identity.json")) == bytes
    refute File.exists?(Path.join(spool, "source_started.json"))
  end

  test "teardown of partially started sources leaves no linked worker" do
    parent = self()
    {:ok, resources} = Supervisor.start_link([], strategy: :one_for_one)
    {:ok, pool} = Supervisor.start_child(resources, {Task.Supervisor, []})

    producer =
      Task.Supervisor.async(pool, fn ->
        send(parent, {:started, self()})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:started, pid}
    assert pid == producer.pid
    assert :ok = Session.stop_resources(resources)
    refute Process.alive?(pid)
    refute Process.alive?(resources)
  end

  defp links do
    {:links, links} = Process.info(self(), :links)
    MapSet.new(links)
  end
end
