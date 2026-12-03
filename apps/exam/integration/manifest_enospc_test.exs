Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.ManifestENOSPCTest do
  # Owns the shared host names and fills the operator-provided ext4 fault volume.
  use ExUnit.Case, async: false

  alias MedFabric.Exam.{
    AcquisitionManifest,
    AcquisitionRecovery,
    DeviceRootLock,
    IntegrationFixtures
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  @moduletag :enospc
  @moduletag timeout: 120_000
  @marker ".med-ex-enospc-fixture.json"

  setup do
    assert :os.type() == {:unix, :linux}
    selected = System.fetch_env!("MED_EX_ENOSPC_ROOT")
    mount = Path.expand(selected)
    assert Path.type(selected) == :absolute
    assert {:ok, %{uid: uid}} = File.stat("/proc/self")
    assert {:ok, %{type: :directory, uid: ^uid, mode: mode}} = File.lstat(mount)
    assert Bitwise.band(mode, 0o022) == 0
    assert {:ok, %{type: :regular, uid: ^uid, size: size}} = File.lstat(Path.join(mount, @marker))
    assert size in 1..4096
    marker = File.read!(Path.join(mount, @marker)) |> JSON.decode!()
    assert Enum.sort(Map.keys(marker)) == Enum.sort(~w(schema mount source max_fill_bytes))
    assert marker["schema"] == "medex.enospc_fixture.v2" and marker["mount"] == mount

    assert is_integer(marker["max_fill_bytes"]) and
             marker["max_fill_bytes"] in 1_048_576..1_073_741_824

    assert is_binary(marker["source"]) and
             Regex.match?(~r/\A\/dev\/loop[0-9]+\z/, marker["source"])

    {json, 0} =
      System.cmd(
        "findmnt",
        ["--json", "--target", mount, "--output", "FSTYPE,SOURCE,TARGET"],
        stderr_to_stdout: true
      )

    assert %{"filesystems" => [%{"fstype" => "ext4", "source" => source, "target" => ^mount}]} =
             JSON.decode!(json)

    assert source == marker["source"]

    {block, 0} =
      System.cmd("stat", ["--file-system", "--format=%S", mount], stderr_to_stdout: true)

    assert String.trim(block) == "4096"
    assert Enum.all?(File.ls!(mount), &(&1 in [@marker, "lost+found"]))
    root = Path.join(mount, "exam-case-#{System.unique_integer([:positive])}")
    filler = Path.join(mount, "exam-filler-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)

    on_exit(fn ->
      File.rm(filler)
      File.rm_rf!(root)
    end)

    %{root: root, filler: filler, fill_limit: marker["max_fill_bytes"]}
  end

  test "actual manifest ENOSPC remains unpromoted and restart retries the identical frozen input",
       f do
    c = IntegrationFixtures.context(f.root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    File.mkdir_p!(AcquisitionManifest.root(c, bind.id))
    :ok = exhaust(f)
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        receive do
          :run -> :ok
        end

        result = AcquisitionManifest.run(c, bind.id, System.monotonic_time(:millisecond) + 30_000)
        send(parent, {:installed, self(), result})

        receive do
          :stop -> :ok
        end
      end)

    :erlang.trace_pattern({IO, :binwrite, 2}, [{:_, [], [{:exception_trace}]}], [:local])
    :erlang.trace(worker, true, [:call, {:tracer, self()}])

    try do
      send(worker, :run)
      assert_receive {:installed, ^worker, {:error, reason}}, 10_000
      assert reason in [:verification_failed, :manifest_install_unknown]
      delivered = :erlang.trace_delivered(worker)
      assert_receive {:trace_delivered, ^worker, ^delivered}
      assert_received {:trace, ^worker, :exception_from, {IO, :binwrite, 2}, {:error, :enospc}}

      assert [[0]] =
               S.rows(
                 c.db,
                 "SELECT count(*) FROM acquisition_manifests WHERE acquisition_id=$1",
                 [bind.id]
               )

      assert {:ok, :ok} = S.verification_uncertain(c.db, bind.id, reason)
      assert {:ok, "verification_blocked"} = S.phase(c.db, bind.id)
      assert Map.has_key?(:sys.get_state(c.root_owner).jobs, bind.id)
    after
      :erlang.trace_pattern({IO, :binwrite, 2}, false, [:local])
      send(worker, :stop)
    end

    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
    [[freeze_id, frozen_digest, frozen_bytes]] = frozen(c, bind.id)
    assert Path.wildcard(Path.join(AcquisitionManifest.root(c, bind.id), "*.manifest.mej1")) == []
    File.rm!(f.filler)

    # The failed job is never silently freed for a second physical owner.
    # Retire the actual root guardian, reopen that root, and run normal recovery
    # before a clinician's explicit retry of the same immutable frozen digest.
    stop_supervised!(DeviceRootLock)

    owner =
      start_supervised!(
        {DeviceRootLock,
         name: IntegrationFixtures.Root,
         root: f.root,
         deployment_uuid: "00000000-0000-4000-8000-000000000002"}
      )

    c = %{
      c
      | root_owner: owner,
        db: %{
          c.db
          | admission:
              {&DeviceRootLock.acquire_control(owner, &1, &2),
               &DeviceRootLock.return_control(owner, &1)}
        }
    }

    assert :ok = IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.startup(c) end)

    assert {:ok, :ok} =
             S.retry_verification(c.db, "encounter", bind.id, "clinician", frozen_digest)

    assert {:ok, digest} = IntegrationFixtures.run_finalization(c, bind.id)
    assert [[^freeze_id, ^frozen_digest, ^frozen_bytes]] = frozen(c, bind.id)

    assert [[^digest]] =
             S.rows(c.db, "SELECT digest FROM acquisition_manifests WHERE acquisition_id=$1", [
               bind.id
             ])

    assert {:ok, manifest} =
             AcquisitionManifest.promoted(
               c,
               "encounter",
               bind.id,
               "clinician",
               digest,
               S.manifest_body_limit()
             )

    assert manifest["freeze_id"] == freeze_id and manifest["frozen_digest"] == frozen_digest
    assert {:ok, bytes} = AcquisitionManifest.read_manifest(c, bind.id, digest)
    assert MedEx.CanonicalJSON.encode(manifest) == bytes

    assert length(
             Path.wildcard(Path.join(AcquisitionManifest.root(c, bind.id), "*.manifest.mej1"))
           ) == 1
  end

  defp frozen(c, id),
    do:
      S.rows(
        c.db,
        "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
        [id]
      )

  defp exhaust(f) do
    {:ok, fd} = :file.open(f.filler, [:raw, :binary, :write, :exclusive])

    try do
      fill(fd, :binary.copy(<<0>>, 1_048_576), f.fill_limit)
    after
      :file.close(fd)
    end
  end

  defp fill(_, _, left) when left <= 0,
    do: flunk("fixture did not reach ENOSPC within declared bound")

  defp fill(fd, block, left) do
    case :file.write(fd, binary_part(block, 0, min(byte_size(block), left))) do
      :ok -> fill(fd, block, left - min(byte_size(block), left))
      {:error, :enospc} -> finish_fill(fd, :binary.copy(<<0>>, 4096), 256)
      other -> flunk("fixture fill did not produce ENOSPC: #{inspect(other)}")
    end
  end

  defp finish_fill(_, _, 0), do: flunk("fixture retained unexpected free blocks")

  defp finish_fill(fd, block, left) do
    case :file.write(fd, block) do
      :ok ->
        finish_fill(fd, block, left - 1)

      {:error, :enospc} ->
        assert :file.sync(fd) in [:ok, {:error, :enospc}]
        :ok

      other ->
        flunk("fixture final fill did not produce ENOSPC: #{inspect(other)}")
    end
  end
end
