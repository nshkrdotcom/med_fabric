Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.AcquisitionRuntimeTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false
  alias MedEx.{Receipt, Staged}

  alias MedFabric.Exam.AcquisitionExpiry

  alias MedFabric.Exam.{
    AcquisitionIngress,
    AcquisitionManifest,
    AcquisitionWire,
    AcquisitionWorkflow,
    Context,
    IntegrationFixtures
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.Encounters
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "staging, terminal recording and independent promotion have distinct durable boundaries",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)

    {:ok, owner, %{receipt: initial}} =
      AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)

    assert initial.durable_sample == 0

    assert {:ok, %{staged: %Staged{classification: :fresh, accepted_sample: 2}}} =
             AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame()})

    assert {:ok, %{receipt: durable}} = AcquisitionIngress.call(owner, :checkpoint)
    assert durable.durable_sample == 2
    assert {:ok, %{receipt: ^durable}} = AcquisitionIngress.call(owner, :checkpoint)

    assert {:ok, %{terminal: true, receipt: terminal}} =
             AcquisitionIngress.call(owner, {:finish, "1", "2", nil})

    assert terminal.journal_generation == durable.journal_generation + 1

    assert [["terminal_recorded", nil, nil]] =
             S.rows(
               c.db,
               "SELECT attempt_state,sealed_index,index_digest FROM stream_attempts WHERE fence=$1",
               [terminal.fence]
             )

    assert Path.wildcard(
             Path.join(
               AcquisitionManifest.attempt_dir(c, bind.id, "audio", terminal.fence),
               "*.index.mej1"
             )
           ) == []

    assert {:ok, %{phase: "settlement_pending"}} = AcquisitionManifest.finish(c, bind, %{})
    assert {:ok, %{phase: "settlement_pending"}} = AcquisitionManifest.finish(c, bind, %{})
    assert {:ok, digest} = IntegrationFixtures.run_finalization(c, bind.id)

    assert {:ok, %{phase: "sealed", digest: ^digest, disposition: "finished"}} =
             AcquisitionManifest.finish(c, bind, %{})

    assert [[1]] =
             S.rows(
               c.db,
               "SELECT count(*) FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
               [bind.id]
             )

    assert [["terminal"]] =
             S.rows(c.db, "SELECT attempt_state FROM stream_attempts WHERE fence=$1", [
               terminal.fence
             ])

    {:ok, manifest} =
      AcquisitionManifest.promoted(
        c,
        "encounter",
        bind.id,
        "clinician",
        digest,
        S.manifest_body_limit()
      )

    assert manifest["schema"] == "medfabric.acquisition-manifest.v4"
    [segment] = manifest["streams"]["audio"]["index"]["segments"]

    read_segment = fn actor ->
      IntegrationFixtures.run_owned(fn ->
        AcquisitionWorkflow.with_segment(
          c,
          "encounter",
          bind.id,
          actor,
          digest,
          "audio",
          segment["first_sample"],
          segment["sha256"],
          fn spec, segment, raw -> {spec, segment, raw} end
        )
      end)
    end

    assert {:ok, {^spec, _, <<1::little-16, -2::little-signed-16>>}} = read_segment.("clinician")
    assert {:error, _} = read_segment.("patient")

    chunk_path =
      Path.join(
        AcquisitionManifest.attempt_dir(c, bind.id, "audio", segment["fence"]),
        MedEx.Storage.File.chunk_name(String.to_integer(segment["chunk"]))
      )

    original_size = File.stat!(chunk_path).size
    {:ok, chunk} = :file.open(String.to_charlist(chunk_path), [:raw, :binary, :read, :write])
    assert :ok = :file.pwrite(chunk, String.to_integer(segment["payload_offset"]), <<0, 0, 0, 0>>)
    assert :ok = :file.sync(chunk)
    assert :ok = :file.close(chunk)
    assert File.stat!(chunk_path).size == original_size

    assert {:error, _} = read_segment.("clinician")
  end

  test "a test-only SQL projection fault preserves actual D for a fresh authenticated handoff", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, hello, principal} = IntegrationFixtures.browser(c)
    {:ok, owner, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame()})
    # Fault injection belongs to this isolated test schema, never the installed service.
    S.rows(
      c.db,
      "CREATE FUNCTION refuse_receipt_projection() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF (NEW.receipt->>'durable_sequence')::bigint>0 THEN RAISE EXCEPTION 'synthetic projection failure'; END IF; RETURN NEW; END $$",
      []
    )

    S.rows(
      c.db,
      "CREATE TRIGGER refuse_receipt_projection BEFORE UPDATE ON stream_attempts FOR EACH ROW EXECUTE FUNCTION refuse_receipt_projection()",
      []
    )

    assert {:error, :outcome_unknown} = AcquisitionIngress.call(owner, :checkpoint)

    assert [["0"]] =
             S.rows(
               c.db,
               "SELECT receipt->>'durable_sequence' FROM stream_attempts WHERE acquisition_id=$1",
               [bind.id]
             )

    S.rows(c.db, "DROP TRIGGER refuse_receipt_projection ON stream_attempts", [])
    {:ok, fresh} = S.admit(c.db, principal, hello)

    assert {:ok, successor, %{receipt: recovered, handoff: handoff}} =
             AcquisitionIngress.open(c, fresh, "audio", spec.descriptor_ref)

    assert recovered.durable_sequence == 1 and recovered.durable_sample == 2
    assert handoff["imported"]["durable_sample"] == "2"

    assert {:ok, %{receipt: duplicate}} =
             AcquisitionIngress.call(successor, {:frame, IntegrationFixtures.frame()})

    assert Receipt.exact_prefix?(duplicate, recovered)
    assert {:ok, %{terminal: true}} = AcquisitionIngress.call(successor, {:finish, "1", "2", nil})
  end

  test "expiry discards volatile tail and an independent worker closes only actual committed evidence",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    {:ok, owner, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame()})
    {:ok, %{receipt: durable}} = AcquisitionIngress.call(owner, :checkpoint)

    {:ok, %{staged: %Staged{}}} =
      AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame(1, 2)})

    assert {:ok, :ok} = Encounters.close(c.db, "encounter", "clinician")
    assert :ok = AcquisitionExpiry.sweep_one(c, bind.id)
    assert {:ok, digest} = IntegrationFixtures.run_finalization(c, bind.id)

    [[manifest]] =
      S.rows(c.db, "SELECT body FROM acquisition_manifests WHERE acquisition_id=$1", [bind.id])

    index = manifest["streams"]["audio"]["index"]
    assert manifest["disposition"] == "interrupted"
    assert index["next_sample"] == "2" and index["terminal"] == "interrupted"
    refute index["fence"] == durable.fence
    assert Enum.any?(manifest["facts"], &(&1["body"]["trailing_loss"] == "unknown"))

    assert {:ok, _} =
             IntegrationFixtures.run_owned(fn ->
               AcquisitionManifest.verify_review(c, "encounter", bind.id, "clinician", digest)
             end)
  end

  test "an expired source with no physical evidence has explicit absence and no fabricated terminal",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    {:ok, :ok} = Encounters.close(c.db, "encounter", "clinician")
    assert :ok = AcquisitionExpiry.sweep_one(c, bind.id)
    assert {:ok, digest} = IntegrationFixtures.run_finalization(c, bind.id)

    {:ok, manifest} =
      AcquisitionManifest.promoted(
        c,
        "encounter",
        bind.id,
        "clinician",
        digest,
        S.manifest_body_limit()
      )

    assert manifest["streams"]["audio"] == %{"state" => "no_evidence"}

    assert [[0]] =
             S.rows(c.db, "SELECT count(*) FROM stream_attempts WHERE acquisition_id=$1", [
               bind.id
             ])
  end

  test "frozen status and closed reconnect do not renew a capture lease or mutate frozen input",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, hello, principal} = IntegrationFixtures.browser(c)
    {:ok, owner, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame()})
    {:ok, _} = AcquisitionIngress.call(owner, :checkpoint)
    {:ok, %{receipt: terminal}} = AcquisitionIngress.call(owner, {:finish, "1", "2", nil})
    {:ok, %{phase: "settlement_pending"}} = AcquisitionManifest.finish(c, bind, %{})
    {:ok, _} = S.settlement(Context.effects(c), bind.id, fn tx, s -> S.freeze(tx, s) end)

    before =
      S.rows(
        c.db,
        "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
        [bind.id]
      )

    S.rows(
      c.db,
      "UPDATE acquisition_sessions SET expires_at=clock_timestamp()-interval '1 second' WHERE id=$1",
      [bind.id]
    )

    [[expiry]] =
      S.rows(c.db, "SELECT expires_at FROM acquisition_sessions WHERE id=$1", [bind.id])

    assert {:ok, %{phase: "finalizing"}} = AcquisitionManifest.finish(c, bind, %{})
    assert {:error, :authority_ended} = S.heartbeat(c.db, bind, "cannot_renew")
    {:ok, fresh} = S.admit(c.db, principal, hello)

    assert {:ok, _, %{terminal: true, receipt: ^terminal}} =
             AcquisitionIngress.open(c, fresh, "audio", spec.descriptor_ref)

    assert [[^expiry]] =
             S.rows(c.db, "SELECT expires_at FROM acquisition_sessions WHERE id=$1", [bind.id])

    assert before ==
             S.rows(
               c.db,
               "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
               [bind.id]
             )

    assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)
  end

  test "pre-freeze resource refusal is bounded and reports unavailable settlement", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _} = IntegrationFixtures.device(c, "plx_spot_check")
    final = %{"count" => "0", "digest" => AcquisitionManifest.inventory_digest([])}
    assert {:ok, %{phase: "settlement_pending"}} = AcquisitionManifest.finish(c, bind, final)

    assert {:ok, :ok} =
             S.verification_resource_refused(c.db, bind.id, :verification_resource_capacity)

    assert {:ok, "settlement_pending"} = S.phase(c.db, bind.id)

    assert {:ok, :ok} =
             S.verification_resource_refused(c.db, bind.id, :verification_resource_capacity)

    assert [["integrity_blocked", "settlement_resource_capacity", 2]] =
             S.rows(
               c.db,
               "SELECT state,blocked_reason,verification_attempts FROM acquisitions WHERE id=$1",
               [bind.id]
             )

    refute bind.id in S.recovery_ids(c.db)

    assert [[0]] =
             S.rows(
               c.db,
               "SELECT count(*) FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
               [bind.id]
             )

    assert {:error, :retry_denied} =
             S.retry_verification(c.db, "encounter", bind.id, "clinician", nil)
  end

  test "frozen capacity refusals and verification starts share one persisted retry budget", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _} = IntegrationFixtures.device(c, "plx_spot_check")
    final = %{"count" => "0", "digest" => AcquisitionManifest.inventory_digest([])}
    {:ok, _} = AcquisitionManifest.finish(c, bind, final)
    {:ok, frozen} = S.settlement(Context.effects(c), bind.id, fn tx, s -> S.freeze(tx, s) end)

    assert {:ok, :ok} =
             S.verification_resource_refused(c.db, bind.id, :verification_resource_capacity)

    assert {:ok, %{attempt: 2}} =
             S.begin_verification(c.db, bind.id, System.monotonic_time(:millisecond) + 300_000)

    assert {:ok, :ok} = S.verification_failed(c.db, bind.id, :verification_failed, true)
    assert {:ok, "verification_blocked"} = S.phase(c.db, bind.id)

    assert {:error, :retry_denied} =
             S.retry_verification(c.db, "encounter", bind.id, "clinician", nil)

    assert {:error, :retry_denied} =
             S.retry_verification(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               String.duplicate("0", 64)
             )

    assert {:ok, :ok} =
             S.retry_verification(c.db, "encounter", bind.id, "clinician", frozen.digest)

    assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)

    assert S.rows(c.db, "SELECT digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1", [
             bind.id
           ]) == [[frozen.digest]]
  end

  test "retired journals require a new generation and are never opened writable again", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, hello, principal} = IntegrationFixtures.browser(c)
    {:ok, owner, %{receipt: old}} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    assert :ok = AcquisitionIngress.call(owner, :retire)

    assert {:error, :readmission_required} =
             AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)

    {:ok, fresh} = S.admit(c.db, principal, hello)

    {:ok, successor, %{receipt: current, handoff: proof}} =
      AcquisitionIngress.open(c, fresh, "audio", spec.descriptor_ref)

    refute old.fence == current.fence
    assert proof["previous"] == Receipt.to_map(old)

    assert :ok = AcquisitionIngress.call(successor, :retire)
    {:ok, latest} = S.admit(c.db, principal, hello)

    assert {:ok, owner, %{receipt: opened, handoff: proof}} =
             AcquisitionIngress.open(c, latest, "audio", spec.descriptor_ref)

    assert proof["ancestors"] == [Receipt.to_map(old)]
    assert proof["previous"] == Receipt.to_map(current)
    assert proof["successor"] == Receipt.to_map(opened)

    binding = %{
      "acquisition" => latest.id,
      "profile" => "browser_microphone",
      "generation" => to_string(latest.generation),
      "connection" => latest.connection,
      "stream" => "audio",
      "fence" => opened.fence,
      "journal_id" => opened.journal_id
    }

    assert {:ok, _} =
             AcquisitionWire.encode("durable", %{
               "binding" => binding,
               "handoff" => proof,
               "receipt" => Receipt.to_map(opened)
             })

    assert {:ok, %{terminal: true}} =
             AcquisitionIngress.call(owner, {:finish, "0", "0", "source_interrupted"})
  end
end
