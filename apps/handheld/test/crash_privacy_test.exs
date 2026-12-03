defmodule MedFabric.Handheld.CrashPrivacyTest do
  # Observe real OTP and application log output across multiple failing owners.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{DeviceControl, Monitor, Paired, Session, Spool}

  setup do
    secret = "private-crash-payload-4ea710"
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), secret <> "-" <> suffix)
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    owner = start_supervised!({Spool, root: root, queue: "root"})
    table = :ets.new(:crash_privacy_test, [:set, :public])

    {_, source} =
      Paired.sources(%{
        "acquisition" => "acq",
        "device" => "device",
        "boot" => "boot",
        "seed" => 1
      })["audio"]

    config = %{"spool" => root, "spool_owner" => owner, "source" => source}
    %{secret: secret, root: root, owner: owner, table: table, config: config, source: source}
  end

  test "a real metadata filesystem failure retires the root without logging its request", c do
    File.mkdir!(Path.join(c.root, "result.json"))
    ref = Process.monitor(c.owner)
    tasks = start_supervised!({Task.Supervisor, []})
    :ok = :sys.log(c.owner, true)

    log =
      capture_log(fn ->
        caller =
          Task.Supervisor.async_nolink(
            tasks,
            Spool,
            :write_metadata,
            [c.owner, "result.json", JSON.encode!(%{"secret" => c.secret})]
          )

        assert {:exit, reason} = Task.yield(caller, 2_000)
        assert match?({:shutdown, {:handheld_failure, _}}, reason)
        assert inspect(reason) =~ "File.Error"
        refute inspect(reason) =~ c.secret
        assert_receive {:DOWN, ^ref, :process, _, {:shutdown, {:handheld_failure, _}}}, 2_000
      end)

    assert log =~ "stage=spool"
    assert log =~ "File.Error"
    assert log =~ "Spool"
    assert_private(log, c.secret)
    assert {_, 0} = System.cmd("flock", ["-n", Path.join(c.root, "spool.lock"), "true"])
  end

  test "a command ledger failure preserves unknown outcome and sanitizes dependent call exits", c do
    control = start_supervised!({DeviceControl, {c.config, "boot", c.table}})
    owner_ref = Process.monitor(c.owner)
    control_ref = Process.monitor(control)
    File.mkdir!(Path.join(c.root, "monitor.json"))
    binding = %{
      "acquisition" => "acq",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "control"
    }
    deadline = System.monotonic_time(:millisecond) + 5_000
    :ets.insert(c.table, {:authority, binding, deadline})

    authority = %{
      nonce: "nonce",
      generation: "1",
      boot: "boot",
      binding: binding,
      deadline: deadline
    }

    command = %{
      "id" => c.secret,
      "fingerprint" => String.duplicate("a", 64),
      "boot" => "boot",
      "target" => "handheld_monitor",
      "generation" => "1",
      "expected_epoch" => "0",
      "gain" => "half",
      "op" => "set_monitor_gain"
    }

    log =
      capture_log(fn ->
        assert {:ok, ticket} = DeviceControl.control(control, c.table, :apply, command, authority)
        assert :ok = DeviceControl.batch_committed(c.table, c.source, [frame()])

        assert_receive {:DOWN, ^owner_ref, :process, _, {:shutdown, {:handheld_failure, _}}},
                       2_000

        assert_receive {:DOWN, ^control_ref, :process, _, {:shutdown, {:handheld_failure, _}}},
                       2_000

        refute_received {:med_ex_monitor, ^ticket, _}
        assert :ets.lookup(c.table, :control) == []
        assert :ets.lookup(c.table, :device_control) == []
      end)

    assert log =~ "stage=device_control"
    assert log =~ "File.Error"
    assert_private(log, c.secret)
  end

  test "a failed admitted batch keeps its unknown-effect reply without an abnormal crash report",
       c do
    queue =
      start_supervised!(
        Supervisor.child_spec(
          {Spool, root: c.root, root_owner: c.owner, queue: "audio"},
          id: :audio_queue
        )
      )

    assert :ok = Spool.register(queue, c.source)
    File.mkdir!(Path.join([c.root, "audio", "0-0.batch"]))
    ref = Process.monitor(queue)

    log =
      capture_log(fn ->
        assert {:error, :outcome_unknown} =
                 Spool.put_batch_and_advance(queue, c.root, "audio", [frame()])

        assert_receive {:DOWN, ^ref, :process, _,
                        {:shutdown, {:handheld_failure, :local_outcome_unknown}}},
                       2_000
      end)

    assert log =~ "stage=spool_batch_audio"
    assert log =~ "File.Error"
    assert_private(log, c.secret)
    assert Process.alive?(c.owner)
  end

  test "dependent owners can retire after the session table has already disappeared", c do
    control = start_supervised!({DeviceControl, {c.config, "boot", c.table}})
    monitor = start_supervised!({Monitor, {c.config, "boot", c.table}})
    :ets.delete(c.table)

    log =
      capture_log(fn ->
        assert :ok = GenServer.stop(control)
        assert :ok = GenServer.stop(monitor)

        assert {:error, :session_unavailable} =
                 DeviceControl.start_link({c.config, "boot", c.table})

        assert {:error, :session_unavailable} = Monitor.start_link({c.config, "boot", c.table})
      end)

    assert_private(log, c.secret)
  end

  test "malformed preflight identity cannot escape through a Session task report", c do
    credential = c.root <> ".credential"
    File.write!(credential, c.secret)
    File.chmod!(credential, 0o600)
    on_exit(fn -> File.rm!(credential) end)
    malformed = ~s({"private":"#{c.secret}")
    assert :ok = Spool.write_metadata(c.owner, "identity.json", malformed)
    tasks = start_supervised!({Task.Supervisor, []})

    config = %{
      "device" => "device",
      "encounter" => "exam",
      "acquisition" => Path.basename(c.root),
      "spool_root" => Path.dirname(c.root),
      "server" => "wss://localhost:443",
      "credential_file" => credential
    }

    log =
      capture_log(fn ->
        caller = Task.Supervisor.async_nolink(tasks, Session, :run, [config, "paired_exam"])

        assert {:exit, {:shutdown, {:handheld_failure, JSON.DecodeError}}} =
                 Task.yield(caller, 2_000)
      end)

    assert log =~ "stage=session"
    assert log =~ "JSON.DecodeError"
    assert_private(log, c.secret)
    assert File.read!(Path.join(c.root, "identity.json")) == malformed
    assert Process.alive?(c.owner)
  end

  test "a lost trace owner stops the optional monitor without exposing its configuration", c do
    config = Map.put(c.config, "trace_monitor", true)
    monitor = start_supervised!({Monitor, {config, "boot", c.table}})
    ref = Process.monitor(monitor)
    :ets.insert(c.table, {:derived_config, "boot", "0", "unity", 0})
    :ok = :sys.suspend(monitor)
    stop_supervised!(Spool)

    log =
      capture_log(fn ->
        Monitor.offer(monitor, c.table, [frame()])
        :ok = :sys.resume(monitor)
        assert_receive {:DOWN, ^ref, :process, _, {:shutdown, {:handheld_failure, _}}}, 2_000
        assert :ets.lookup(c.table, :monitor_owner) == []
      end)

    assert log =~ "stage=monitor"
    assert log =~ "noproc"
    assert_private(log, c.secret)
  end

  defp frame do
    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: 0,
        config_epoch: 0,
        sequence: 0,
        first_sample: 0,
        sample_count: 960,
        payload: :binary.copy(<<4, 0>>, 960)
      })

    {0, raw, 1, 960}
  end

  defp assert_private(log, secret) do
    refute log =~ secret
    refute log =~ "CRASH REPORT"
    refute log =~ "Last message"
  end
end
