Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.SchemaRecoveryIntegrationTest do
  # Uses fixed host names and hot-reloads source with SourceBarrier.
  use ExUnit.Case, async: false

  alias MedFabric.Domain.Evidence
  alias MedFabric.Domain.Review
  alias MedFabric.Exam.{AcquisitionIngress, AcquisitionRecovery, Context, DeviceRootLock}
  alias MedFabric.Exam.IntegrationFixtures, as: F
  alias MedFabric.Interop.FhirClient

  alias MedFabric.Store.{
    AcquisitionSessions,
    Deliveries,
    DeviceSessions,
    Encounters,
    Postgres,
    Records,
    Recovery
  }

  setup context, do: F.trusted_tmp(context)
  @uuid "00000000-0000-4000-8000-000000000002"

  test "blocked MFRI4 inventory binds credential, browser authority and sequence state", %{
    tmp_dir: base
  } do
    {c, maintenance, path} = offline_fixture(base)
    assert DeviceSessions.enroll(c.db, "restore_device", String.duplicate("secret", 8))

    assert {:ok, :ok} =
             Encounters.browser_session(c.db, "restore_browser", "encounter", "patient", :patient)

    assert {:ok, %{semantic_inventory_sha256: digest}} =
             AcquisitionRecovery.block_inventory(c, maintenance, path)

    bytes = File.read!(path)
    refute String.contains?(bytes, "restore_device")
    refute String.contains?(bytes, "restore_browser")
    assert {:ok, ^digest} = AcquisitionRecovery.verify_inventory_file(c, path)

    # Offline fault injection deliberately bypasses ordinary Store mutations.
    for {change, restore} <- [
          {"UPDATE device_credentials SET revoked=true WHERE device_id='restore_device'",
           "UPDATE device_credentials SET revoked=false WHERE device_id='restore_device'"},
          {"UPDATE browser_sessions SET revoked=true WHERE id='restore_browser'",
           "UPDATE browser_sessions SET revoked=false WHERE id='restore_browser'"}
        ] do
      Postgrex.query!(Postgres.pool(c.db), change, [])
      assert {:error, _} = AcquisitionRecovery.verify_inventory_file(c, path)
      Postgrex.query!(Postgres.pool(c.db), restore, [])
    end

    assert {:ok, ^digest} = AcquisitionRecovery.verify_inventory_file(c, path)
    Postgrex.query!(Postgres.pool(c.db), "SELECT nextval('acquisition_facts_ordinal_seq')", [])
    assert {:error, _} = AcquisitionRecovery.verify_inventory_file(c, path)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
  end

  test "fresh schema is idempotent, identity is immutable and drift fails closed", %{
    tmp_dir: root
  } do
    c = F.context(root)
    assert {:ok, :ok} = Postgres.migrate(c.db, @uuid)

    assert {:error, {:rejected, :incompatible_deployment}} =
             Postgres.migrate(c.db, "00000000-0000-4000-8000-000000000003")

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE deployment_identity SET deployment_uuid='00000000-0000-4000-8000-000000000003'",
        []
      )
    end

    Postgrex.query!(Postgres.pool(c.db), "DROP INDEX one_active_profile", [])
    assert {:error, {:rejected, :schema_drift}} = Postgres.migrate(c.db, @uuid)
  end

  test "unexpected existing tables are refused without changing retained rows", %{tmp_dir: root} do
    c = F.context(root)

    Postgrex.query!(
      Postgres.pool(c.db),
      "CREATE TABLE retained_data (value text NOT NULL)",
      []
    )

    Postgrex.query!(
      Postgres.pool(c.db),
      "INSERT INTO retained_data VALUES ('retain')",
      []
    )

    before = Postgres.identity(c.db)

    tables =
      "SELECT tablename FROM pg_tables WHERE schemaname=current_schema() ORDER BY tablename"

    expected = Postgrex.query!(Postgres.pool(c.db), tables, []).rows

    assert {:error, {:rejected, :incompatible_schema}} = Postgres.migrate(c.db, @uuid)
    assert Postgrex.query!(Postgres.pool(c.db), tables, []).rows == expected

    assert Postgrex.query!(
             Postgres.pool(c.db),
             "SELECT value FROM retained_data",
             []
           ).rows == [["retain"]]

    assert Postgres.identity(c.db) == before
  end

  test "receipt shape, source binding, exact terminal identity and source immutability are durable SQL guards",
       %{tmp_dir: root} do
    c = F.context(root)
    {bind, _, _, _} = F.browser(c)

    {:ok, attempt} =
      AcquisitionSessions.scoped(
        c.db,
        bind,
        fn tx, s -> AcquisitionSessions.reserve_attempt(tx, s, "audio") end,
        :update
      )

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE stream_attempts SET receipt='{}'::jsonb WHERE fence=$1",
        [attempt.fence]
      )
    end

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE acquisition_sessions SET boot='other' WHERE id=$1",
        [
          bind.id
        ]
      )
    end

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE acquisitions SET profile='paired_exam',source_kind='device' WHERE id=$1",
        [bind.id]
      )
    end

    assert [[nil]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT receipt FROM stream_attempts WHERE fence=$1",
               [attempt.fence]
             )
  end

  test "restored namespace remains blocked without later complete authoritative evidence", %{
    tmp_dir: base
  } do
    {c, maintenance, path} = offline_fixture(base)

    assert {:ok, :ok} =
             Encounters.browser_session(
               c.db,
               "recovery_patient",
               "encounter",
               "patient",
               :patient
             )

    assert {:ok, %{semantic_inventory_sha256: digest}} =
             AcquisitionRecovery.block_inventory(c, maintenance, path)

    assert {:error, :restore_reconciliation_required} =
             AcquisitionSessions.create_browser(
               c.db,
               "encounter",
               "patient",
               "recovery_patient",
               "page",
               "request"
             )

    assert {:ok, ^digest} = AcquisitionRecovery.verify_inventory_file(c, path)

    {:ok, body} = Evidence.pulse_rate(76, DateTime.utc_now(), "clinician")
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)

    assert {:error, :restore_reconciliation_required} =
             Records.put_manual(c.db, "encounter", "post_cutpoint", "clinician", body)

    # Deliberate test-only offline mutation; verification alone cannot authorize it.
    Postgrex.query!(Postgres.pool(c.db), "SELECT nextval('acquisition_facts_ordinal_seq')", [])
    assert {:error, _} = AcquisitionRecovery.verify_inventory_file(c, path)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
  end

  test "host restore verifies actual journals and manifests and rejects post-cut-point orphan artifacts",
       %{tmp_dir: base} do
    {c, maintenance, path} = offline_fixture(base)
    {bind, spec, _, _} = F.browser(c)
    {:ok, writer, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(writer, {:frame, F.frame()})
    {:ok, _} = AcquisitionIngress.call(writer, :checkpoint)
    {:ok, _} = AcquisitionIngress.call(writer, {:finish, "1", "2", nil})
    assert {:ok, _digest} = F.finalize(c, bind)

    assert {:ok, %{semantic_inventory_sha256: digest}} =
             AcquisitionRecovery.block_inventory(c, maintenance, path)

    assert {:ok, ^digest} = AcquisitionRecovery.verify_inventory_file(c, path)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
    File.mkdir_p!(Path.join([c.artifact_dir, "acquisitions-v4", String.duplicate("a", 64)]))

    assert {:error, :unaccounted_acquisition_artifacts} =
             AcquisitionRecovery.verify_inventory_file(c, path)

    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
  end

  test "changed root authority at the locked restore boundary cannot verify or unblock", %{
    tmp_dir: base
  } do
    {c, maintenance, path} = offline_fixture(base)

    assert {:ok, %{semantic_inventory_sha256: _digest}} =
             AcquisitionRecovery.block_inventory(c, maintenance, path)

    anchor =
      "         {:ok, ^identity} <- Recovery.offline_identity(context.db),\n         :ok <- RootAuthority.check(context.root_owner, context.artifact_dir, proof),"

    replacement =
      "         {:ok, ^identity} <- Recovery.offline_identity(context.db),\n         _ = MedFabric.SourceBarrier.pause(:locked_restore_root, :before),\n         :ok <- RootAuthority.check(context.root_owner, context.artifact_dir, proof),"

    MedFabric.SourceBarrier.with_source(AcquisitionRecovery, [{anchor, replacement}], fn ->
      parent = self()
      original_token = :sys.get_state(c.root_owner).token

      {worker, monitor} =
        spawn_monitor(fn ->
          receive do
            :run -> :ok
          end

          send(parent, {:restored, self(), AcquisitionRecovery.verify_inventory_file(c, path)})
        end)

      MedFabric.SourceBarrier.arm(:locked_restore_root, worker)
      send(worker, :run)
      assert_receive {:fabric_barrier, ^worker, :locked_restore_root, token, :before}, 1_000
      :sys.replace_state(c.root_owner, fn state -> %{state | token: make_ref()} end)

      try do
        send(worker, {:fabric_continue, token})
        assert_receive {:restored, ^worker, {:error, :root_ownership_lost}}, 2_000
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
        assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
      after
        :sys.replace_state(c.root_owner, fn state -> %{state | token: original_token} end)
      end
    end)
  end

  test "an older coherent database cannot omit a later native observation, intent and possibly sent request",
       %{tmp_dir: base} do
    {c, maintenance, path} = offline_fixture(base)
    {:ok, body} = Evidence.pulse_rate(76, DateTime.utc_now(), "clinician")
    {:ok, _} = Records.put_manual(c.db, "encounter", "later_evidence", "clinician", body)
    {:ok, source} = Records.manual(c.db, "encounter", "later_evidence", "clinician")

    {:ok, plan} =
      Review.plan(
        source,
        "clinician",
        "later_decision",
        %{"decision" => "accept"},
        DateTime.utc_now()
      )

    {:ok, %{observations: [id]}} = Records.accept_plan(c.db, plan)
    {:ok, intent} = Deliveries.get(c.db, id)
    {:ok, native} = Deliveries.observation(c.db, id)
    refs = %{"patient_ref" => "Patient/one", "encounter_ref" => "Encounter/one"}

    {:ok, resource} =
      FhirClient.resource_checked(
        native,
        %{"system" => intent.identifier_system, "value" => id},
        refs
      )

    bytes = FhirClient.canonical_bytes(resource)

    {:ok, :ok} =
      Deliveries.save_mapping(c.db, id, %{
        destination: "http://example.invalid/fhir",
        refs: refs,
        version: FhirClient.mapping_version(),
        resource: resource,
        bytes: bytes,
        fingerprint: MedEx.Serialization.sha256(bytes),
        qualified: false,
        qualification_ref: nil
      })

    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, claim)

    {:ok, "unresolved"} =
      Deliveries.record_attempt_outcome(c.db, claim, {:unknown, :response_lost})

    assert {:ok, %{semantic_inventory_sha256: _}} =
             AcquisitionRecovery.block_inventory(c, maintenance, path)

    {old_c, old_maint, _} = offline_fixture(Path.join(base, "older"), :older_offline)
    assert {:ok, :ok} = Recovery.exclude_writers(old_c.db, old_maint)
    assert {:ok, _} = Recovery.block_offline(old_c.db)

    assert {:error, _} = AcquisitionRecovery.verify_inventory_file(old_c, path)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(old_c.db)
    assert [[0]] = AcquisitionSessions.rows(old_c.db, "SELECT count(*) FROM observations", [])
  end

  defp offline_fixture(base, prefix \\ :schema_offline) do
    File.mkdir_p!(base)
    url = System.fetch_env!("DATABASE_URL")
    name = "mf_exam_schema_" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
    admin = start_supervised!({Postgres, url: url, pool_size: 1}, id: {prefix, :admin})
    Postgrex.query!(admin, "CREATE DATABASE " <> name, [])
    target = URI.to_string(%{URI.parse(url) | path: "/" <> name})

    on_exit(fn ->
      {:ok, cleanup} = Postgres.start_link(url: url, pool_size: 1)

      try do
        Postgrex.query!(cleanup, "DROP DATABASE " <> name <> " WITH (FORCE)", [])
      after
        GenServer.stop(cleanup)
      end
    end)

    pool = start_supervised!({Postgres, url: target, pool_size: 1}, id: {prefix, :target})
    assert {:ok, :ok} = Postgres.migrate(Postgres.bootstrap(pool), @uuid)

    assert {:ok, :ok} =
             Encounters.open(Postgres.bootstrap(pool), %{
               "exam" => "encounter",
               "patient_actor" => "patient",
               "clinician_actor" => "clinician"
             })

    root = Path.join(base, "artifacts")
    reg = :"#{prefix}_reg_#{System.unique_integer([:positive])}"
    writers = :"#{prefix}_writers_#{System.unique_integer([:positive])}"
    pubsub = :"#{prefix}_pubsub_#{System.unique_integer([:positive])}"
    owner_name = :"#{prefix}_owner_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: reg}, id: {prefix, :reg})

    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: writers},
      id: {prefix, :w}
    )

    start_supervised!({Phoenix.PubSub, name: pubsub}, id: {prefix, :ps})

    owner =
      start_supervised!(
        {DeviceRootLock, name: owner_name, root: root, deployment_uuid: @uuid},
        id: {prefix, :owner}
      )

    c = %Context{
      db: %Postgres{pool: pool, lane: :offline},
      urgent_db: %Postgres{pool: pool, lane: :urgent},
      effect_db: %Postgres{pool: pool, lane: :effects},
      root_owner: owner,
      artifact_dir: root,
      registry: reg,
      writers: writers,
      pubsub: pubsub
    }

    {c, %Postgres{pool: admin, lane: :offline}, Path.join(base, "cut.mfri")}
  end
end
