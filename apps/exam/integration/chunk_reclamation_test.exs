Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.ChunkReclamationTest do
  use ExUnit.Case, async: false
  alias MedEx.Receipt
  alias MedEx.Storage.File, as: Storage
  alias MedEx.Storage.Journal

  alias MedFabric.Exam.{
    AcquisitionIngress,
    AcquisitionManifest,
    AcquisitionRecovery,
    DeviceRootLock,
    IntegrationFixtures
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.Postgres
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "quiescent receiptless preparation is reclaimed and its quota epoch advances", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    attempt = abandoned(c, bind, spec)
    dir = AcquisitionManifest.attempt_dir(c, bind.id, "audio", attempt.fence)
    epoch = :sys.get_state(c.root_owner).allocation_epoch
    assert File.exists?(Path.join(dir, "00000001.mec4"))
    assert :ok = IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.startup(c) end)
    # Cold evidence alone is not readiness; structural recovery owns that transition.
    assert {:error, :maintenance_busy} = DeviceRootLock.maintain(c)
    assert :ok = DeviceRootLock.reconciled(c.root_owner)
    assert :ok = IntegrationFixtures.run_owned(fn -> DeviceRootLock.maintain(c) end)
    refute File.exists?(dir)
    assert :sys.get_state(c.root_owner).allocation_epoch > epoch
    assert :sys.get_state(c.root_owner).resources == %{}

    assert [[nil, "quiescent"]] =
             S.rows(c.db, "SELECT receipt,attempt_state FROM stream_attempts WHERE fence=$1", [
               attempt.fence
             ])
  end

  test "reachable predecessor chunks survive later successor reclamation", %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, hello, principal} = IntegrationFixtures.browser(c)
    old = durable(c, bind, spec, 0)
    assert {:ok, next_bind} = S.admit(c.db, principal, hello)
    current = durable(c, next_bind, spec, 1)
    old_path = chunk(c, bind.id, old.fence)
    new_path = chunk(c, bind.id, current.fence)
    bytes = {File.read!(old_path), File.read!(new_path)}
    assert :ok = IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.startup(c) end)
    assert bytes == {File.read!(old_path), File.read!(new_path)}

    recovered =
      IntegrationFixtures.run_owned(fn ->
        Storage.recover(Path.dirname(new_path),
          stream: spec,
          fence: current.fence,
          root_owner: c.root_owner,
          known_receipt: current
        )
      end)

    assert {:ok, prefix} = recovered
    assert Enum.any?(prefix.provenance.ancestor_receipts, &Receipt.exact_prefix?(&1, old))
  end

  test "a disconnected durable receipt is pinned before any reconnect", %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    receipt = durable(c, bind, spec, 0)
    path = chunk(c, bind.id, receipt.fence)
    before = File.read!(path)
    assert {:ok, :ok} = S.disconnected(c.db, bind)
    assert :ok = IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.startup(c) end)
    assert File.read!(path) == before

    assert [[stored]] =
             S.rows(c.db, "SELECT receipt FROM stream_attempts WHERE fence=$1", [receipt.fence])

    assert stored == Receipt.to_map(receipt)
  end

  test "an older SQL snapshot retains newer unaccounted chunks for investigation", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)

    assert {:ok, :ok} =
             Postgrex.transaction(Postgres.pool(c.db), fn snapshot ->
               Postgrex.query!(
                 snapshot,
                 "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ",
                 []
               )

               assert [[0]] = S.rows(snapshot, "SELECT count(*) FROM stream_attempts", [])
               receipt = durable(c, bind, spec, 0)
               path = chunk(c, bind.id, receipt.fence)
               before = File.read!(path)
               old_context = %{c | db: snapshot}

               assert {:error, :unaccounted_stream_artifacts} =
                        AcquisitionRecovery.startup(old_context)

               assert {:error, :maintenance_busy} = DeviceRootLock.maintain(old_context)
               assert :ok = DeviceRootLock.reconciled(c.root_owner)

               assert {:error, {:blocked_integrity, :unaccounted_stream_artifacts}} =
                        DeviceRootLock.maintain(old_context)

               assert File.read!(path) == before
               :ok
             end)
  end

  @tag timeout: 60_000
  test "VM death after unlink preserves pinned bytes and restart completes cleanup", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, hello, principal} = IntegrationFixtures.browser(c)
    pinned = durable(c, bind, spec, 0)
    before = File.read!(chunk(c, bind.id, pinned.fence))
    assert {:ok, second_bind} = S.admit(c.db, principal, hello)
    first = abandoned(c, second_bind, spec)
    assert {:ok, third_bind} = S.admit(c.db, principal, hello)
    second = abandoned(c, third_bind, spec)
    [[schema]] = S.rows(c.db, "SELECT current_schema()", [])
    :ok = stop_supervised(DeviceRootLock)

    {output, status} = cleanup_vm(root, schema, true)
    assert status == 86, output
    assert output =~ "cleanup_unlinked", output
    assert File.read!(chunk(c, bind.id, pinned.fence)) == before
    {output, status} = cleanup_vm(root, schema, false)
    assert status == 0, output
    assert output =~ "cleanup_restarted", output
    assert File.read!(chunk(c, bind.id, pinned.fence)) == before

    for attempt <- [first, second] do
      refute File.exists?(AcquisitionManifest.attempt_dir(c, bind.id, "audio", attempt.fence))
    end

    assert [[stored]] =
             S.rows(c.db, "SELECT receipt FROM stream_attempts WHERE fence=$1", [pinned.fence])

    assert stored == Receipt.to_map(pinned)
  end

  @tag timeout: 60_000
  test "disappearance after the destructive boundary fails closed and preserves pinned bytes", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, hello, principal} = IntegrationFixtures.browser(c)
    pinned = durable(c, bind, spec, 0)
    before = File.read!(chunk(c, bind.id, pinned.fence))
    assert {:ok, next_bind} = S.admit(c.db, principal, hello)
    attempt = abandoned(c, next_bind, spec)
    dir = AcquisitionManifest.attempt_dir(c, bind.id, "audio", attempt.fence)
    [[schema]] = S.rows(c.db, "SELECT current_schema()", [])
    :ok = stop_supervised(DeviceRootLock)

    {output, status} = cleanup_vm(root, schema, :disappear)
    assert status == 1, output
    assert output =~ "cleanup_disappeared", output
    assert File.dir?(dir)
    assert File.read!(chunk(c, bind.id, pinned.fence)) == before
  end

  test "scrub advances a known busy key after releasing its partially acquired gates", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, hello} = IntegrationFixtures.device(c)

    for name <- ["audio", "ecg"] do
      assert {:ok, spec} = MedEx.Serialization.stream_spec(hello["descriptors"][name])
      assert {:ok, _, _} = AcquisitionIngress.open(c, bind, name, spec.descriptor_ref)
    end

    assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)
    assert :ok = DeviceRootLock.reconciled(c.root_owner)
    [[key]] = S.rows(c.db, "SELECT artifact_key FROM acquisitions WHERE id=$1", [bind.id])
    held = {bind.id, "ecg"}
    assert :ok = DeviceRootLock.gate(c.root_owner, held)

    try do
      assert {:next, ^key, {:refused, :effect_in_flight}} =
               IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.scrub_next(c, "") end)

      gates = :sys.get_state(c.root_owner).gates
      assert Map.keys(gates) == [held]
      assert gates[held].owner == self()

      assert :end =
               IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.scrub_next(c, key) end)
    after
      assert :ok = DeviceRootLock.release(c.root_owner, held)
    end

    assert {:next, ^key, :verified} =
             IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.scrub_next(c, "") end)

    assert :sys.get_state(c.root_owner).gates == %{}
  end

  test "unreadable chunk during startup, scrub and maintenance returns transient refusal without inhibiting",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    receipt = durable(c, bind, spec, 0)
    path = chunk(c, bind.id, receipt.fence)
    assert :ok = DeviceRootLock.reconciled(c.root_owner)
    File.chmod!(path, 0o000)

    try do
      assert {:error, {:read_failed, :eacces}} =
               IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.startup(c) end)
    after
      File.chmod!(path, 0o600)
    end

    assert :ok = IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.startup(c) end)
    assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)

    {paired, hello} = IntegrationFixtures.device(c)
    {:ok, audio} = MedEx.Serialization.stream_spec(hello["descriptors"]["audio"])
    candidate = abandoned(c, paired, audio)
    candidate_dir = AcquisitionManifest.attempt_dir(c, paired.id, "audio", candidate.fence)
    [[sealed_key]] = S.rows(c.db, "SELECT artifact_key FROM acquisitions WHERE id=$1", [bind.id])

    cursor =
      case AcquisitionRecovery.scrub_next(c, "") do
        {:next, ^sealed_key, :verified} -> ""
        {:next, key, :ineligible} -> key
      end

    File.chmod!(path, 0o000)

    try do
      assert {:next, ^sealed_key, {:refused, {:read_failed, :eacces}}} =
               IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.scrub_next(c, cursor) end)

      assert :sys.get_state(c.root_owner).gates == %{}

      assert {:error, {:maintenance_refused, {:read_failed, :eacces}}} =
               IntegrationFixtures.run_owned(fn -> DeviceRootLock.maintain(c) end)

      assert File.dir?(candidate_dir)
      assert {:ok, %{recovery_state: "current"}} = Postgres.identity(c.db)
    after
      File.chmod!(path, 0o600)
    end

    assert {:next, _, :verified} =
             IntegrationFixtures.run_owned(fn -> AcquisitionRecovery.scrub_next(c, cursor) end)

    # Advance the fixture past the maintenance cooldown without sleeping.
    :sys.replace_state(c.root_owner, fn state ->
      %{state | last_maintenance: state.last_maintenance - 30_000}
    end)

    assert :ok = IntegrationFixtures.run_owned(fn -> DeviceRootLock.maintain(c) end)
    refute File.exists?(candidate_dir)
  end

  @tag timeout: 60_000
  test "inhibit_on_contradiction! exits 78 with confirmed durable block or unconfirmed outage log",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    [[schema]] = S.rows(c.db, "SELECT current_schema()", [])
    :ok = stop_supervised(DeviceRootLock)

    {out_down, status_down} = inhibit_vm(root, schema, false)
    assert status_down == 78, out_down
    assert out_down =~ "integrity_contradiction_inhibit_unconfirmed", out_down
    assert {:ok, %{recovery_state: "current"}} = Postgres.identity(c.db)

    {out_ok, status_ok} = inhibit_vm(root, schema, true)
    assert status_ok == 78, out_ok
    assert out_ok =~ "stage=integrity_contradiction_inhibit ", out_ok
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
  end

  defp durable(c, bind, spec, sequence) do
    IntegrationFixtures.run_owned(fn ->
      assert {:ok, ingress, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)

      assert {:ok, _} =
               AcquisitionIngress.call(
                 ingress,
                 {:frame, IntegrationFixtures.frame(sequence, sequence * 2)}
               )

      assert {:ok, %{receipt: receipt}} = AcquisitionIngress.call(ingress, :checkpoint)
      assert :ok = AcquisitionIngress.call(ingress, :retire)
      receipt
    end)
  end

  defp abandoned(c, bind, spec) do
    assert {:ok, {attempt, _, _}} =
             S.reserve_stream(c.effect_db, bind, "audio", spec.descriptor_ref)

    dir = AcquisitionManifest.attempt_dir(c, bind.id, "audio", attempt.fence)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    bytes =
      Journal.preamble(
        1,
        %{fence: attempt.fence, journal_id: "unpublished-preparation", stream_id: "audio"}
      )

    File.write!(Path.join(dir, "00000001.mec4"), bytes)

    assert {:ok, _} =
             S.settlement(c.effect_db, bind.id, fn tx, _ ->
               S.mark_attempt(tx, attempt.fence, "quiescent")
             end)

    attempt
  end

  defp chunk(c, id, fence),
    do: Path.join(AcquisitionManifest.attempt_dir(c, id, "audio", fence), "00000001.mec4")

  defp cleanup_vm(root, schema, mode) do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    source_barrier = Path.expand("../test/support/source_barrier.exs", __DIR__)

    script = """
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    Code.require_file(#{inspect(source_barrier)})
    {:ok, db} = MedFabric.Store.Postgres.start_link(url: System.fetch_env!("DATABASE_URL"),
      parameters: [search_path: #{inspect(schema)}], pool_size: 4)
    {:ok, owner} = MedFabric.Exam.DeviceRootLock.start_link(name: nil,
      root: #{inspect(root)}, deployment_uuid: "00000000-0000-4000-8000-000000000002")
    ordinary = %MedFabric.Store.Postgres{pool: db, lane: :ordinary,
      durability_policy: %{commit: :local_durable, schema: #{inspect(schema)}}}
    effects = %{ordinary | lane: :effects}
    context = %MedFabric.Exam.Context{db: ordinary, effect_db: effects, root_owner: owner,
      artifact_dir: #{inspect(root)}, registry: nil, writers: nil, pubsub: nil}
    run = fn ->
      :ok = MedFabric.Exam.AcquisitionRecovery.startup(context)
      :ok = MedFabric.Exam.DeviceRootLock.reconciled(owner)
      :ok = MedFabric.Exam.DeviceRootLock.maintain(context)
    end
    case #{inspect(mode)} do
    :disappear ->
      needle = "case File.rm(Path.join(dir, name)) do"
      patched = "File.rm!(Path.join(dir, name))\\n" <>
        "      IO.puts(\\\"cleanup_disappeared\\\")\\n      " <> needle
      MedFabric.SourceBarrier.with_source(MedFabric.Exam.ChunkReclamation,
        [{needle, patched}], run)
      System.halt(20)
    true ->
      needle = "case File.rm(Path.join(dir, name)) do\\n        :ok -> {:cont, :ok}"
      patched = "case File.rm(Path.join(dir, name)) do\\n" <>
        "        :ok -> IO.puts(\\\"cleanup_unlinked\\\"); System.halt(86)"
      MedFabric.SourceBarrier.with_source(MedFabric.Exam.ChunkReclamation,
        [{needle, patched}], run)
      System.halt(20)
    false ->
      run.()
      IO.puts("cleanup_restarted")
      GenServer.stop(owner)
      GenServer.stop(db)
      System.halt(0)
    end
    """

    System.cmd(executable, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script], stderr_to_stdout: true)
  end

  defp inhibit_vm(root, schema, reachable?) do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    source_barrier = Path.expand("../test/support/source_barrier.exs", __DIR__)

    script = """
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    Logger.configure(level: :info)
    Code.require_file(#{inspect(source_barrier)})
    {:ok, db} = MedFabric.Store.Postgres.start_link(url: System.fetch_env!("DATABASE_URL"),
      parameters: [search_path: #{inspect(schema)}], pool_size: 2)
    if not #{inspect(reachable?)}, do: GenServer.stop(db)
    {:ok, owner} = MedFabric.Exam.DeviceRootLock.start_link(name: nil,
      root: #{inspect(root)}, deployment_uuid: "00000000-0000-4000-8000-000000000002")
    urgent = %MedFabric.Store.Postgres{pool: db, lane: :urgent,
      durability_policy: %{commit: :local_durable, schema: #{inspect(schema)}}}
    context = %MedFabric.Exam.Context{db: urgent, urgent_db: urgent, effect_db: urgent,
      root_owner: owner, artifact_dir: #{inspect(root)}, registry: nil, writers: nil, pubsub: nil}
    module = MedFabric.Exam.AcquisitionRecovery
    MedFabric.SourceBarrier.with_source(
      module,
      [{"System.halt(78)", "Logger.flush(); System.halt(78)"}],
      fn -> module.inhibit_on_contradiction!(context, :unaccounted_stream_artifacts) end
    )
    """

    System.cmd(executable, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script], stderr_to_stdout: true)
  end
end
