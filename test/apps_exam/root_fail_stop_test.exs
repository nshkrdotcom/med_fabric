defmodule MedFabric.Exam.RootFailStopTest do
  # Each destructive fault runs in a separate child VM and private root.
  use ExUnit.Case, async: true
  alias MedFabric.Exam.IntegrationFixtures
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

  test "trust loss stops the whole writable VM, including detached owners", %{root: root} do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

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
      IO.puts("fault ready #{kind}")
      case #{inspect(kind)} do
        :owner_kill -> Process.exit(owner,:kill);Process.sleep(1_000);System.halt(20)
        :lock_replacement -> File.rm!(Path.join(root,"capture-service.lock"));File.write!(Path.join(root,"capture-service.lock"),"");File.chmod!(Path.join(root,"capture-service.lock"),0o600)
        :marker_symlink ->
          marker=Path.join(root,"deployment-v4.json")
          File.rename!(marker,marker<>"-moved")
          File.ln_s!(marker<>"-moved",marker)
        :chmod -> File.chmod!(root,0o777)
        :symlink -> File.rename!(root,root<>"-moved");File.ln_s!(root<>"-moved",root)
        :replacement -> File.rename!(root,root<>"-moved");File.mkdir!(root);File.chmod!(root,0o700)
      end
      GenServer.call(owner,{:med_ex_root_ownership,root})
      System.halt(20)
      """

      {output, status} =
        System.cmd(executable, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script],
          stderr_to_stdout: true
        )

      assert output =~ "fault ready #{kind}", output
      assert status == 1, output
    end
  end

  test "worker death after physical writer admission retains the job and fail-stops shutdown", %{
    root: root
  } do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    fixture =
      IntegrationFixtures.module_info(:compile)
      |> Keyword.fetch!(:source)
      |> to_string()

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
      {:physical_writer, ^worker, _writer} -> :ok
    after
      15_000 -> System.halt(20)
    end
    state = :sys.get_state(owner)
    true = Map.has_key?(state.jobs, "acquisition")
    true = Map.has_key?(state.resources, "fence")
    false = MedFabric.Exam.DeviceRootLock.verification_retired?(owner, "acquisition", worker)
    IO.puts("admitted writer retained")
    Process.exit(worker, :kill)
    receive do
      {:DOWN, ^ref, :process, ^worker, :killed} -> :ok
    after
      15_000 -> System.halt(20)
    end
    GenServer.stop(owner, :shutdown, 35_000)
    System.halt(20)
    """

    {output, status} =
      System.cmd(executable, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script],
        stderr_to_stdout: true
      )

    assert output =~ "admitted writer retained", output
    assert status == 1, output
  end
end
