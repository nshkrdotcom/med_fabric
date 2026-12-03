defmodule MedFabric.Exam.RootOwnershipTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.EffectiveUID
  alias MedFabric.Exam.{AcquisitionWire, DeviceRootLock}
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
               {:reserve_resources, "paired", "new", 1, 1, token, epoch, 0, 0, :capture}
             )

    assert :ok = DeviceRootLock.reserve_attempt(owner, "paired", "new", 1, 1)
  end

  test "try-only permits reserve ordinary and urgent control independently", %{root: root} do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})

    assert {:ok, ordinary} = GenServer.call(owner, {:control_permit, ["a"], :ordinary})
    assert {:error, :control_busy} = GenServer.call(owner, {:control_permit, ["a"], :ordinary})
    assert {:ok, other} = GenServer.call(owner, {:control_permit, ["b"], :ordinary})
    assert {:error, :control_busy} = GenServer.call(owner, {:control_permit, ["c"], :ordinary})
    assert {:ok, urgent} = GenServer.call(owner, {:control_permit, ["a"], :urgent})
    assert {:error, :control_busy} = GenServer.call(owner, {:control_permit, ["b"], :urgent})

    for token <- [ordinary, other, urgent],
        do: assert(:ok == GenServer.call(owner, {:control_returned, token}))

    assert {:ok, token} = GenServer.call(owner, {:control_permit, ["a", "b"], :ordinary})
    assert {:error, :control_busy} = GenServer.call(owner, {:control_permit, ["b"], :ordinary})
    assert :ok = GenServer.call(owner, {:control_returned, token})
  end

  test "busy control permits close clock and status requests for reconciliation", %{root: root} do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})

    {:ok, permit} = GenServer.call(owner, {:control_permit, ["a"], :ordinary})

    binding = %{
      "acquisition" => "a",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "c"
    }

    state = %{
      context: %{
        db: %Postgres{
          pool: nil,
          lane: :control,
          admission:
            {&DeviceRootLock.acquire_control(owner, &1, &2),
             &DeviceRootLock.return_control(owner, &1)}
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

    :ok = GenServer.call(owner, {:control_returned, permit})
  end

  test "death cannot return a checkout permit or an effect gate", %{root: root} do
    owner = start_supervised!({DeviceRootLock, name: nil, root: root, deployment_uuid: @uuid})

    parent = self()

    worker =
      spawn(fn ->
        {:ok, token} = GenServer.call(owner, {:control_permit, ["a"], :ordinary})
        :ok = DeviceRootLock.gate(owner, {"a", "audio"})
        send(parent, {:reserved, self(), token})

        receive do
          :die -> :ok
        end
      end)

    assert_receive {:reserved, ^worker, token}
    ref = Process.monitor(worker)
    send(worker, :die)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    # Neither another caller nor a successor can return the dead owner's permit,
    # whether or not the root has consumed its monitor notification yet.
    assert {:error, :checkout_cleanup_unknown} = GenServer.call(owner, {:control_returned, token})
    assert {:error, :control_busy} = GenServer.call(owner, {:control_permit, ["a"], :ordinary})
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
