defmodule MedFabric.Exam.RootOwnershipTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.EffectiveUID
  alias MedFabric.Exam.{AcquisitionRecovery, AcquisitionWire, AcquisitionWorkflow, DeviceRootLock}
  alias MedFabric.Exam.DeviceRootLock.Filesystem
  alias MedFabric.ExamWeb.AcquisitionSocket
  alias MedFabric.Store.Postgres
  @uuid "00000000-0000-4000-8000-000000000002"

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-root-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "a concurrent retirement invalidates a disk measurement without exhausting capacity", %{
    root: root
  } do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})
    assert :ok = DeviceRootLock.reserve_attempt(owner, "paired", "old", 1, 1)
    assert {:ok, ^root, token, epoch} = GenServer.call(owner, :allocation_context)
    assert :ok = DeviceRootLock.attempt_quiescent(owner, "old")

    assert {:error, :resource_measurement_changed} =
             GenServer.call(
               owner,
               {:reserve_resources, "paired", "new", 1, 1, token, epoch, 0, 0, :capture,
                System.monotonic_time(:millisecond) + 1_000}
             )

    assert :ok = DeviceRootLock.reserve_attempt(owner, "paired", "new", 1, 1)
  end

  test "dead unconfirmed source admission cannot be replaced or rearmed", %{root: root} do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})
    parent = self()

    {source, ref} =
      spawn_monitor(fn ->
        send(parent, {:reserved, DeviceRootLock.admit_source(owner, "pending", self())})
      end)

    assert_receive {:reserved, :ok}
    assert_receive {:DOWN, ^ref, :process, ^source, :normal}
    assert {:error, :root_source_capacity} = DeviceRootLock.admit_source(owner, "pending", self())

    assert {:error, :prior_effect_not_quiescent} =
             DeviceRootLock.source_quiescent(owner, "pending")

    assert {:error, _} = DeviceRootLock.rearm_eligible(owner, "pending")
  end

  test "dead poisoned gate is not a rearm or source retirement proof", %{root: root} do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})
    parent = self()
    key = {"pending", "audio"}

    {source, ref} =
      spawn_monitor(fn ->
        send(parent, {:gate, DeviceRootLock.gate(owner, key)})
      end)

    assert_receive {:gate, :ok}
    assert_receive {:DOWN, ^ref, :process, ^source, :normal}

    assert {:error, :prior_effect_not_quiescent} =
             DeviceRootLock.rearm_eligible(owner, "pending")

    assert {:error, :prior_effect_not_quiescent} =
             DeviceRootLock.source_quiescent(owner, "pending")

    assert {:ok, _, _} = DeviceRootLock.rearm_eligible(owner, "unrelated")
  end

  test "trace projection never exceeds 800 points at page boundaries" do
    spec = %{encoding: :s16le, channels: [%{calibration: :unknown, label: "ECG"}]}

    for rows <- [1, 799, 800, 801, 1_599, 1_600, 1_601] do
      trace = AcquisitionWorkflow.trace(spec, 0, :binary.copy(<<1::little-signed-16>>, rows))
      assert length(String.split(trace.points)) <= 800
      assert trace.end_sample == rows
      assert trace.low == 1 and trace.high == 1
    end
  end

  test "allocation counts hard-linked names and rejects symbolic links", %{root: root} do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})
    {:ok, ^root, token, _} = GenServer.call(owner, :allocation_context)
    deadline = System.monotonic_time(:millisecond) + 10_000

    assert {:ok, _, before_count} =
             Filesystem.allocation(owner, root, token, deadline)

    file = Path.join(root, "with-tab\tname")
    File.write!(file, "data")
    File.ln!(file, Path.join(root, "second-name"))

    assert {:ok, _, count} =
             Filesystem.allocation(owner, root, token, deadline)

    assert count == before_count + 2
    File.ln_s!(file, Path.join(root, "symlink"))

    assert {:error, :untrusted_artifact_inventory} =
             Filesystem.allocation(owner, root, token, deadline)
  end

  test "unavailable SQL pool closes clock and status requests for reconciliation" do
    binding = %{
      "acquisition" => "a",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "c"
    }

    state = %{
      context: %{
        urgent_db: %Postgres{pool: nil, lane: :urgent},
        db: %Postgres{
          pool: nil,
          lane: :ordinary
        }
      },
      principal: %{kind: :device},
      bind: %{id: "a"},
      binding: binding,
      operation_id: nil,
      probe: {"probe-id", "audio", 0}
    }

    for {type, fields} <- [
          {"probe", %{"stream" => "audio"}},
          {"probe_reply", %{"id" => "probe-id", "d2" => "1", "d3" => "2"}},
          {"anchor",
           %{
             "stream" => "audio",
             "method" => "fixture_acquisition_tick",
             "sample_index" => "0",
             "tick" => "1",
             "error_us" => "2"
           }},
          {"status", %{}}
        ] do
      raw =
        fields
        |> Map.merge(%{
          "schema" => AcquisitionWire.schema(),
          "operation_id" => "op",
          "binding" => binding,
          "type" => type
        })
        |> JSON.encode!()

      assert {:stop, :normal, {1011, "reconcile_required"}, _} =
               AcquisitionSocket.handle_in({raw, [opcode: :text]}, state)
    end
  end

  test "deadline refuses new gate and exact slot readback does not retire another owner", %{
    root: root
  } do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})
    key = {"job", "audio"}
    expired = System.monotonic_time(:millisecond) - 1
    assert {:error, :verification_deadline} = DeviceRootLock.gate(owner, key, expired)
    assert :ok = DeviceRootLock.verification_slot(owner, "job")
    assert :ok = DeviceRootLock.gate(owner, key)
    assert :ok = DeviceRootLock.gate(owner, key, expired)
    refute DeviceRootLock.verification_gate_finished?(owner, key, :release)
    assert :ok = DeviceRootLock.release(owner, key)
    assert DeviceRootLock.verification_gate_finished?(owner, key, :release)

    task = Task.async(fn -> DeviceRootLock.verification_gate_finished?(owner, key, :release) end)
    refute Task.await(task)
    assert :ok = DeviceRootLock.verification_done(owner, "job")
    refute DeviceRootLock.verification_gate_finished?(owner, key, :release)
  end

  test "death cannot return an effect gate", %{root: root} do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})

    parent = self()

    worker =
      spawn(fn ->
        :ok = DeviceRootLock.gate(owner, {"a", "audio"})
        send(parent, {:reserved, self()})

        receive do
          :die -> :ok
        end
      end)

    assert_receive {:reserved, ^worker}
    ref = Process.monitor(worker)
    send(worker, :die)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    assert {:error, reason} = DeviceRootLock.gate(owner, {"a", "audio"})
    assert reason in [:prior_effect_quiescence_required, :effect_in_flight]
  end

  test "explicit release permits a terminal reply until a successor claims the gate", %{
    root: root
  } do
    {:ok, owner} = DeviceRootLock.start_link(name: nil, root: root, deployment_uuid: @uuid)

    key = {"acquisition", "audio"}
    assert :ok = DeviceRootLock.gate(owner, key)
    assert :ok = DeviceRootLock.bind_connection(owner, key, "old", self())
    assert DeviceRootLock.current_connection?(owner, key, "old")
    assert :ok = DeviceRootLock.release(owner, key)
    assert DeviceRootLock.current_connection?(owner, key, "old")

    assert :ok = DeviceRootLock.gate(owner, key)
    assert :ok = DeviceRootLock.release(owner, key)
    refute DeviceRootLock.current_connection?(owner, key, "old")
    GenServer.stop(owner)
  end

  test "oversized unpublished evidence is capacity, not proved preparation corruption", %{
    root: root
  } do
    path = Path.join(root, "partial")
    {:ok, fd} = :file.open(path, [:raw, :binary, :write])
    assert {:ok, 67_108_865} = :file.position(fd, 67_108_865)
    assert :ok = :file.truncate(fd)
    assert :ok = :file.close(fd)

    assert {:error, :artifact_inventory_capacity} =
             AcquisitionRecovery.unpublished_preparation(root)

    assert File.stat!(path).size == 67_108_865
  end

  test "wrong types and writable nonsticky ancestors fail closed", %{root: root} do
    file = Path.join(root, "file")
    File.write!(file, "")
    assert {:error, :untrusted_artifact_root} = DeviceRootLock.trusted_path(file)
    nested = Path.join(root, "nested")
    File.mkdir!(nested)
    File.chmod!(nested, 0o700)
    File.chmod!(root, 0o777)
    assert {:error, :untrusted_artifact_root} = DeviceRootLock.trusted_path(nested)
  end

  test "a root owned by a different effective UID is denied", %{root: root} do
    {:ok, uid} = EffectiveUID.resolve()

    if uid == 0 do
      File.chown!(root, 1)
      assert {:error, :untrusted_artifact_root} = DeviceRootLock.trusted_path(root)
      File.chown!(root, uid)
    else
      assert {:error, :untrusted_artifact_root} = DeviceRootLock.trusted_path("/")
    end
  end
end
