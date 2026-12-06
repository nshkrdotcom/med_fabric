Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.SchemaRecoveryIntegrationTest do
  # Uses fixed host names and hot-reloads source with SourceBarrier.
  use ExUnit.Case, async: false

  alias MedEx.Storage.RootAuthority
  alias MedFabric.Domain.Evidence
  alias MedFabric.Domain.Review
  alias MedFabric.Exam.AcquisitionIngress
  alias MedFabric.Exam.AcquisitionRecovery
  alias MedFabric.Exam.IntegrationFixtures, as: F
  alias MedFabric.Interop.FhirClient
  alias MedFabric.Store.AcquisitionSessions
  alias MedFabric.Store.Deliveries
  alias MedFabric.Store.DeviceSessions
  alias MedFabric.Store.Encounters
  alias MedFabric.Store.Postgres
  alias MedFabric.Store.Records
  alias MedFabric.Store.Recovery

  setup context, do: F.trusted_tmp(context)
  @uuid "00000000-0000-4000-8000-000000000002"

  test "blocked inventory binds credential and browser authority and sequence state", %{
    tmp_dir: root
  } do
    c = F.context(root)
    assert DeviceSessions.enroll(c.db, "restore_device", String.duplicate("secret", 8))

    assert {:ok, :ok} =
             Encounters.browser_session(c.db, "restore_browser", "encounter", "patient", :patient)

    [[cut]] = AcquisitionSessions.rows(c.db, "SELECT pg_current_wal_lsn()::text", [])
    assert {:ok, :ok} = Recovery.block(c.db, cut)
    assert {:ok, inventory} = Recovery.inventory(c.db)

    assert {:ok, %{"catalog" => %{"tables" => tables, "sequences" => sequences}}} =
             Recovery.inspect_inventory(inventory.bytes, inventory.digest)

    assert map_size(tables) == 20
    assert map_size(sequences) == 2
    assert [%{"key_sha256" => _, "row_sha256" => _}] = tables["device_credentials"]
    refute String.contains?(inventory.bytes, "restore_device")
    refute String.contains?(inventory.bytes, "restore_browser")

    {:ok, %{root: owned_root, token: token}} =
      F.run_owned(fn -> RootAuthority.request(c.root_owner, c.artifact_dir) end)

    proof = %{
      root: owned_root,
      root_owner: c.root_owner,
      root_token: token,
      prefixes: [],
      manifests: %{}
    }

    # Offline fault injection deliberately bypasses ordinary Store mutations.
    for {change, restore} <- [
          {"UPDATE device_credentials SET revoked=true WHERE device_id='restore_device'",
           "UPDATE device_credentials SET revoked=false WHERE device_id='restore_device'"},
          {"UPDATE browser_sessions SET revoked=true WHERE id='restore_browser'",
           "UPDATE browser_sessions SET revoked=false WHERE id='restore_browser'"}
        ] do
      Postgrex.query!(Postgres.pool(c.db), change, [])

      assert {:error, :missing_or_changed_post_cut_point_facts} =
               F.run_owned(fn ->
                 Recovery.verify_aggregate(c.db, inventory.bytes, inventory.digest, proof)
               end)

      Postgrex.query!(Postgres.pool(c.db), restore, [])
    end

    Postgrex.query!(Postgres.pool(c.db), "SELECT nextval('acquisition_facts_ordinal_seq')", [])

    assert {:error, :missing_or_changed_post_cut_point_facts} =
             F.run_owned(fn ->
               Recovery.verify_aggregate(c.db, inventory.bytes, inventory.digest, proof)
             end)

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
    tmp_dir: root
  } do
    c = F.context(root)

    assert {:ok, :ok} =
             Encounters.browser_session(
               c.db,
               "recovery_patient",
               "encounter",
               "patient",
               :patient
             )

    [[cut]] = AcquisitionSessions.rows(c.db, "SELECT pg_current_wal_lsn()::text", [])
    assert {:ok, :ok} = Recovery.block(c.db, cut)

    assert {:error, :restore_reconciliation_required} =
             AcquisitionSessions.create_browser(
               c.db,
               "encounter",
               "patient",
               "recovery_patient",
               "page",
               "request"
             )

    assert {:error, :invalid_authority_inventory} =
             Recovery.verify_aggregate(c.db, "{}", String.duplicate("0", 64), %{})

    assert {:ok, %{bytes: bytes, digest: digest}} = Recovery.inventory(c.db)

    assert {:error, :root_ownership_unverified} =
             Recovery.verify_aggregate(c.db, bytes, digest, %{
               old_service_quiescent: true,
               post_cut_point_accounted: true
             })

    {:ok, %{root: owned_root, token: token}} =
      F.run_owned(fn ->
        RootAuthority.request(c.root_owner, c.artifact_dir)
      end)

    proof = %{
      root: owned_root,
      root_owner: c.root_owner,
      root_token: token,
      prefixes: [],
      manifests: %{}
    }

    assert {:ok, ^digest} =
             F.run_owned(fn -> Recovery.verify_aggregate(c.db, bytes, digest, proof) end)

    {:ok, body} = Evidence.pulse_rate(76, DateTime.utc_now(), "clinician")
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)

    assert {:error, :restore_reconciliation_required} =
             Records.put_manual(c.db, "encounter", "post_cutpoint", "clinician", body)

    # Deliberate test-only offline mutation; diagnostic success cannot authorize it.
    Postgrex.query!(Postgres.pool(c.db), "SELECT nextval('acquisition_facts_ordinal_seq')", [])

    assert {:error, :missing_or_changed_post_cut_point_facts} =
             F.run_owned(fn -> Recovery.verify_aggregate(c.db, bytes, digest, proof) end)

    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
  end

  test "host restore verifies actual journals and manifests and rejects post-cut-point orphan artifacts",
       %{tmp_dir: root} do
    c = F.context(root)
    {bind, spec, _, _} = F.browser(c)
    {:ok, writer, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(writer, {:frame, F.frame()})
    {:ok, _} = AcquisitionIngress.call(writer, :checkpoint)
    {:ok, _} = AcquisitionIngress.call(writer, {:finish, "1", "2", nil})
    assert {:ok, _digest} = F.finalize(c, bind)
    [[cut]] = AcquisitionSessions.rows(c.db, "SELECT pg_current_wal_lsn()::text", [])
    {:ok, :ok} = Recovery.block(c.db, cut)
    assert {:ok, inventory} = inventory(c)
    assert {:ok, _} = verify_aggregate(c, inventory.bytes, inventory.digest)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
    File.mkdir_p!(Path.join([root, "acquisitions-v4", String.duplicate("a", 64)]))

    assert {:error, :unaccounted_acquisition_artifacts} =
             verify_aggregate(c, inventory.bytes, inventory.digest)

    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
  end

  test "changed root authority at the locked restore boundary cannot mark deployment current", %{
    tmp_dir: root
  } do
    c = F.context(root)
    [[cut]] = AcquisitionSessions.rows(c.db, "SELECT pg_current_wal_lsn()::text", [])
    {:ok, :ok} = Recovery.block(c.db, cut)
    {:ok, inventory} = Recovery.inventory(c.db)

    {:ok, authority} =
      F.run_owned(fn ->
        RootAuthority.request(c.root_owner, c.artifact_dir)
      end)

    proof = %{
      root: authority.root,
      root_owner: c.root_owner,
      root_token: authority.token,
      prefixes: [],
      manifests: %{}
    }

    anchor = "    verify_artifacts!(tx, proof)\n    unless root_proof(proof) == :ok"

    replacement =
      "    verify_artifacts!(tx, proof)\n    MedFabric.SourceBarrier.pause(:locked_restore_root, :before)\n    unless root_proof(proof) == :ok"

    MedFabric.SourceBarrier.with_source(Recovery, [{anchor, replacement}], fn ->
      parent = self()

      {worker, monitor} =
        spawn_monitor(fn ->
          receive do
            :run -> :ok
          end

          send(
            parent,
            {:restored, self(),
             Recovery.verify_aggregate(c.db, inventory.bytes, inventory.digest, proof)}
          )
        end)

      MedFabric.SourceBarrier.arm(:locked_restore_root, worker)
      send(worker, :run)
      assert_receive {:fabric_barrier, ^worker, :locked_restore_root, token, :before}, 1_000
      :sys.replace_state(c.root_owner, fn state -> %{state | token: make_ref()} end)

      try do
        send(worker, {:fabric_continue, token})
        assert_receive {:restored, ^worker, {:error, :root_ownership_unverified}}, 2_000
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
        assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(c.db)
      after
        :sys.replace_state(c.root_owner, fn state -> %{state | token: authority.token} end)
      end
    end)
  end

  test "an older coherent database cannot omit a later native observation, intent and possibly sent request",
       %{tmp_dir: root} do
    c = F.context(root)
    [[cut]] = AcquisitionSessions.rows(c.db, "SELECT pg_current_wal_lsn()::text", [])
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

    {:ok, :ok} = Recovery.block(c.db, cut)
    {:ok, later} = inventory(c)

    schema = "older_test_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Postgrex.query!(Postgres.pool(c.db), "CREATE SCHEMA " <> schema, [])

    on_exit(fn ->
      {:ok, cleanup} = Postgres.start_link(url: System.fetch_env!("DATABASE_URL"))
      Postgrex.query!(cleanup, "DROP SCHEMA " <> schema <> " CASCADE", [])
      GenServer.stop(cleanup)
    end)

    old =
      start_supervised!(
        Supervisor.child_spec(
          {Postgres, url: System.fetch_env!("DATABASE_URL"), parameters: [search_path: schema]},
          id: :older_database
        )
      )

    old = Postgres.bootstrap(old, schema)
    {:ok, :ok} = Postgres.migrate(old, @uuid)

    {:ok, :ok} =
      Encounters.open(old, %{
        "exam" => "encounter",
        "patient_actor" => "patient",
        "clinician_actor" => "clinician"
      })

    {:ok, :ok} = Recovery.block(old, cut)

    assert {:error, :missing_or_changed_post_cut_point_facts} =
             verify_aggregate(%{c | db: old}, later.bytes, later.digest)

    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(old)
    assert [[0]] = AcquisitionSessions.rows(old, "SELECT count(*) FROM observations", [])
  end

  defp inventory(context) do
    F.run_owned(fn -> AcquisitionRecovery.inventory(context) end)
  end

  defp verify_aggregate(context, bytes, digest) do
    F.run_owned(fn -> AcquisitionRecovery.verify_aggregate(context, bytes, digest) end)
  end
end
