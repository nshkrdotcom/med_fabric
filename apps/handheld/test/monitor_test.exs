defmodule MedFabric.Handheld.MonitorTest do
  use ExUnit.Case, async: true
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{DeviceControl, Monitor, Paired, Spool}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "control-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    table = :ets.new(:control_test, [:set, :public])

    :ets.insert(
      table,
      {:authority, control_binding(), System.monotonic_time(:millisecond) + 30_000}
    )

    {_, spec} =
      Paired.sources(%{
        "acquisition" => "acq",
        "device" => "device",
        "boot" => "boot",
        "seed" => 1
      })["audio"]

    {:ok, root: root, table: table, spec: spec}
  end

  test "commands apply at an actual committed boundary with no monitor process", c do
    control =
      start_supervised!(
        {DeviceControl, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}}
      )

    assert {:ok, ticket} =
             DeviceControl.control(control, c.table, :apply, command(), authority(5_000))

    assert :ok = DeviceControl.batch_committed(c.table, c.spec, [frame(3, 2_880)])

    assert_receive {:med_ex_monitor, ^ticket, %{"status" => "applied", "epoch" => "1"} = result},
                   1_000

    assert result["application"]["first_sample"] == "2880"
    assert :ets.lookup(c.table, :monitor_owner) == []
    saved = Spool.read_json(Path.join(c.root, "monitor.json"), nil)
    assert saved["cache"]["command"]["result"] == result
    stop_supervised!(DeviceControl)

    control =
      start_supervised!(
        {DeviceControl, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}}
      )

    assert {:ok, query} =
             DeviceControl.control(control, c.table, :readback, command(), authority(5_000))

    assert_receive {:med_ex_monitor, ^query, ^result}
  end

  test "a reserved first committed boundary cannot be overwritten while control is suspended",
       c do
    control =
      start_supervised!(
        {DeviceControl, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}}
      )

    :ok = :sys.suspend(control)

    assert {:ok, ticket} =
             DeviceControl.control(control, c.table, :apply, command(), authority(5_000))

    DeviceControl.batch_committed(c.table, c.spec, [frame(3, 2_880)])
    for q <- 4..100, do: DeviceControl.batch_committed(c.table, c.spec, [frame(q, q * 960)])

    assert [{:control, ^ticket, _, _, _, :apply, %{first_sample: 2_880}}] =
             :ets.lookup(c.table, :control)

    assert {:message_queue_len, count} = Process.info(control, :message_queue_len)
    assert count <= 2
    :ok = :sys.resume(control)
    assert_receive {:med_ex_monitor, ^ticket, %{"status" => "applied"} = result}
    assert result["application"]["first_sample"] == "2880"
  end

  test "late boundary notification never reports a guessed later applied sample", c do
    control =
      start_supervised!(
        {DeviceControl, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}}
      )

    assert {:ok, ticket} =
             DeviceControl.control(control, c.table, :apply, command(), authority(20))

    :sys.get_state(control)
    :ok = :sys.suspend(control)
    DeviceControl.batch_committed(c.table, c.spec, [frame(1, 960)])
    Process.sleep(30)
    :ok = :sys.resume(control)
    assert_receive {:med_ex_monitor, ^ticket, %{"status" => "rejected"} = result}, 1_000
    assert result["application"]["first_sample"] == "unknown"
    assert :sys.get_state(control).ledger["epoch"] == "0"

    assert {:ok, query} =
             DeviceControl.control(control, c.table, :readback, command(), authority(5_000))

    assert_receive {:med_ex_monitor, ^query, ^result}
  end

  test "capacity blocks new commands but exact cached readback remains available at 4096", c do
    control =
      start_supervised!(
        {DeviceControl, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}}
      )

    assert {:ok, ticket} =
             DeviceControl.control(control, c.table, :apply, command(), authority(5_000))

    DeviceControl.batch_committed(c.table, c.spec, [frame(1, 960)])
    assert_receive {:med_ex_monitor, ^ticket, result}
    stop_supervised!(DeviceControl)
    path = Path.join(c.root, "monitor.json")
    ledger = Spool.read_json(path, nil)
    template = ledger["cache"]["command"]

    cache =
      Enum.reduce(1..4095, ledger["cache"], fn number, cache ->
        id = "cached-#{number}"

        entry = %{
          template
          | "command" => Map.put(template["command"], "id", id),
            "result" => Map.put(template["result"], "id", id)
        }

        Map.put(cache, id, entry)
      end)

    Spool.write!(path, JSON.encode!(%{ledger | "cache" => cache}))

    control =
      start_supervised!(
        {DeviceControl, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}}
      )

    assert {:ok, cached} =
             DeviceControl.control(control, c.table, :readback, command(), authority(5_000))

    assert_receive {:med_ex_monitor, ^cached, ^result}
    fresh = command() |> Map.put("id", "new") |> Map.put("expected_epoch", "1")

    assert {:ok, refused} =
             DeviceControl.control(control, c.table, :apply, fresh, authority(5_000))

    assert_receive {:med_ex_monitor, ^refused, %{"status" => "rejected"}}
    assert map_size(:sys.get_state(control).ledger["cache"]) == 4096
  end

  test "invalid durable ledger is a critical control refusal even when preview is disabled", c do
    path = Path.join(c.root, "monitor.json")

    for bytes <- ["{}", ~s({"boot":"boot","boot":"other","epoch":"0","gain":"unity","cache":{}})] do
      File.write!(path, bytes)

      assert {:error, :invalid_monitor_ledger} =
               DeviceControl.start_link(
                 {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}
               )

      assert File.read!(path) == bytes
    end
  end

  test "monitor latest offers are bounded and an unapplied reserved boundary is dropped", c do
    :ets.insert(c.table, {:derived_config, "boot", "0", "unity", 0})

    monitor =
      start_supervised!({Monitor, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}})

    :ok = :sys.suspend(monitor)
    for q <- 0..1000, do: Monitor.offer(monitor, c.table, [frame(q, q * 960)])
    assert {:message_queue_len, 1} = Process.info(monitor, :message_queue_len)

    :ets.insert(
      c.table,
      {:control, make_ref(), self(), command(), authority(5_000), :apply, %{first_sample: 0}}
    )

    :ok = :sys.resume(monitor)
    :sys.get_state(monitor)
    assert :ets.lookup(c.table, :latest) == []
    :ets.delete(c.table, :control)
    Monitor.offer(monitor, c.table, [frame(1001, 960_960)])
    :sys.get_state(monitor)
    assert [{:latest, _, _, [_]}] = :ets.lookup(c.table, :latest)
  end

  test "a different source descriptor cannot supply the reserved command boundary", c do
    control =
      start_supervised!(
        {DeviceControl, {%{"spool" => c.root, "source" => c.spec}, "boot", c.table}}
      )

    assert {:ok, ticket} =
             DeviceControl.control(control, c.table, :apply, command(), authority(5_000))

    foreign = %{c.spec | descriptor_ref: String.duplicate("f", 64)}
    DeviceControl.batch_committed(c.table, foreign, [frame(1, 960)])

    assert_receive {:med_ex_monitor, ^ticket,
                    %{"status" => "rejected", "application" => %{"first_sample" => "unknown"}}},
                   1000

    assert :sys.get_state(control).ledger["epoch"] == "0"
  end

  defp command,
    do: %{
      "id" => "command",
      "fingerprint" => String.duplicate("a", 64),
      "boot" => "boot",
      "target" => "handheld_monitor",
      "generation" => "1",
      "expected_epoch" => "0",
      "gain" => "half",
      "op" => "set_monitor_gain"
    }

  defp authority(ms),
    do: %{
      nonce: "nonce",
      generation: "1",
      boot: "boot",
      binding: control_binding(),
      deadline: System.monotonic_time(:millisecond) + ms
    }

  defp control_binding,
    do: %{
      "acquisition" => "acq",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "control"
    }

  defp frame(q, sample) do
    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: 0,
        config_epoch: 0,
        sequence: q,
        first_sample: sample,
        sample_count: 960,
        payload: :binary.copy(<<4, 0>>, 960)
      })

    {q, raw, q + 1, sample + 960}
  end
end
