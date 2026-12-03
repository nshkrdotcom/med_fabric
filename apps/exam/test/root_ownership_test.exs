defmodule MedFabric.Exam.RootOwnershipTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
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

  test "expected root refusal does not crash a non-trapping caller or expose its namespace", %{
    root: root
  } do
    sentinel = "synthetic-root-secret-e6df08f1"
    File.write!(Path.join(root, sentinel), sentinel)

    log =
      capture_log(fn ->
        assert {:error, :unmarked_artifact_namespace} =
                 DeviceRootLock.start_link(
                   name: __MODULE__.Owner,
                   root: root,
                   deployment_uuid: @uuid
                 )
      end)

    assert Process.alive?(self())
    assert Process.whereis(__MODULE__.Owner) == nil
    refute log =~ sentinel
    refute log =~ "crasher"
  end

  test "trust loss stops the whole writable VM, including detached owners", %{root: root} do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.map(:code.get_path(), &List.to_string/1)

    for kind <- [:chmod, :symlink, :replacement, :owner_kill, :lock_replacement, :marker_symlink] do
      target = Path.join(root, Atom.to_string(kind))

      script = """
      root=#{inspect(target)}
      File.mkdir!(root)
      File.chmod!(root,0o700)
      {:ok,owner}=MedFabric.Exam.DeviceRootLock.start_link(name: ChildRootOwner,root: root,deployment_uuid: #{inspect(@uuid)})
      {:ok,_}=GenServer.call(owner,{:med_ex_root_ownership,root})
      {:error,:root_ownership_lost}=GenServer.call(owner,{:med_ex_root_ownership,Path.dirname(root)})
      true=Process.alive?(owner)
      state=:sys.get_state(owner)
      {:connected,guardian}=Port.info(state.port,:connected)
      true=guardian==state.guardian and guardian != owner
      Process.unlink(owner)
      case #{inspect(kind)} do
        :owner_kill -> Process.exit(owner,:kill);Process.sleep(1_000);System.halt(20)
        :lock_replacement -> File.rm!(Path.join(root,"capture-service.lock"));File.write!(Path.join(root,"capture-service.lock"),"");File.chmod!(Path.join(root,"capture-service.lock"),0o600)
        :marker_symlink -> marker=Path.join(root,"deployment-v3.json");File.rename!(marker,marker<>"-moved");File.ln_s!(marker<>"-moved",marker)
        :chmod -> File.chmod!(root,0o777)
        :symlink -> File.rename!(root,root<>"-moved");File.ln_s!(root<>"-moved",root)
        :replacement -> File.rename!(root,root<>"-moved");File.mkdir!(root);File.chmod!(root,0o700)
      end
      GenServer.call(owner,{:med_ex_root_ownership,root})
      System.halt(20)
      """

      {_output, status} =
        System.cmd(executable, ["-pa"] ++ paths ++ ["-e", script], stderr_to_stdout: true)

      assert status == 1
    end
  end

  test "worker death after physical writer admission retains the job and fail-stops shutdown", %{
    root: root
  } do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.map(:code.get_path(), &List.to_string/1)
    fixture = Path.expand("../integration/support/fixtures.exs", __DIR__)

    script = """
    Code.require_file(#{inspect(fixture)})
    root = #{inspect(root)}
    {:ok, owner} = MedFabric.Exam.DeviceRootLock.start_link(name: ChildRootOwner,
      root: root, deployment_uuid: #{inspect(@uuid)})
    parent = self()
    worker = spawn(fn ->
      :ok = MedFabric.Exam.DeviceRootLock.verification_slot(owner, "acquisition")
      :ok = MedFabric.Exam.DeviceRootLock.gate(owner, {"acquisition", "audio"})
      :ok = MedFabric.Exam.DeviceRootLock.reserve_attempt(owner, "acquisition", "fence",
        536_870_912, 120_000, {:settlement, "audio"})
      spec = MedFabric.Exam.IntegrationFixtures.spec("audio", "acquisition", "device", "boot")
      now = System.monotonic_time(:millisecond)
      {:ok, writer} = MedEx.StreamWriter.start_link(owner: self(), stream: spec, fence: "fence",
        artifact_dir: Path.join(root, "attempt"), root_owner: owner,
        limits: MedFabric.Store.AcquisitionSessions.writer_limits(spec),
        admit_by: now + 2_000, wait_until: now + 10_000)
      send(parent, {:physical_writer, self(), writer})
      receive do :hold -> :ok end
    end)
    ref = Process.monitor(worker)
    receive do
      {:physical_writer, ^worker, _writer} -> Process.exit(worker, :kill)
    after
      15_000 -> System.halt(20)
    end
    receive do {:DOWN, ^ref, :process, ^worker, :killed} -> :ok end
    state = :sys.get_state(owner)
    true = Map.has_key?(state.jobs, "acquisition")
    true = Map.has_key?(state.resources, "fence")
    false = MedFabric.Exam.DeviceRootLock.verification_retired?(owner, "acquisition", worker)
    GenServer.stop(owner, :shutdown, 35_000)
    System.halt(20)
    """

    {_output, status} =
      System.cmd(executable, ["-pa"] ++ paths ++ ["-e", script], stderr_to_stdout: true)

    assert status == 1
  end

  test "try-only permits reserve ordinary and urgent control independently", %{root: root} do
    owner =
      start_supervised!(
        {DeviceRootLock, name: __MODULE__.Owner, root: root, deployment_uuid: @uuid}
      )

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
    owner =
      start_supervised!(
        {DeviceRootLock, name: __MODULE__.Owner, root: root, deployment_uuid: @uuid}
      )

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
    owner =
      start_supervised!(
        {DeviceRootLock, name: __MODULE__.Owner, root: root, deployment_uuid: @uuid}
      )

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
    # Synchronize the root's monitor processing without timing-dependent sleeps.
    :sys.get_state(owner)
    assert {:error, :checkout_cleanup_unknown} = GenServer.call(owner, {:control_returned, token})
    assert {:error, :control_busy} = GenServer.call(owner, {:control_permit, ["a"], :ordinary})
    assert {:error, reason} = DeviceRootLock.gate(owner, {"a", "audio"})
    assert reason in [:prior_effect_quiescence_required, :effect_in_flight]
  end

  test "explicit release permits a terminal reply until a successor claims the gate", %{
    root: root
  } do
    {:ok, owner} =
      DeviceRootLock.start_link(name: __MODULE__.Owner, root: root, deployment_uuid: @uuid)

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
