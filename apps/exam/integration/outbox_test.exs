Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.OutboxIntegrationTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false

  alias MedFabric.Domain.Evidence
  alias MedFabric.Domain.Review
  alias MedFabric.Exam.DeliveryWorker
  alias MedFabric.Exam.IntegrationFixtures, as: F
  alias MedFabric.Interop.FhirClient
  alias MedFabric.Store.AcquisitionSessions
  alias MedFabric.Store.Deliveries
  alias MedFabric.Store.Encounters
  alias MedFabric.Store.Postgres
  alias MedFabric.Store.Records

  setup context, do: F.trusted_tmp(context)

  defp reconcile(c, id, result) do
    {:ok, snapshot} = Deliveries.reconciliation_snapshot(c.db, id)
    Deliveries.reconcile(c.db, snapshot, result)
  end

  defp intent(c, qualified) do
    {:ok, body} = Evidence.pulse_rate(76, ~U[2026-11-24 12:00:00Z], "clinician")
    {:ok, _} = Records.put_manual(c.db, "encounter", "manual_one", "clinician", body)
    {:ok, source} = Records.manual(c.db, "encounter", "manual_one", "clinician")

    {:ok, plan} =
      Review.plan(
        source,
        "clinician",
        "review_one",
        %{"decision" => "accept"},
        ~U[2026-11-24 12:01:00Z]
      )

    {:ok, %{observations: [id]}} = Records.accept_plan(c.db, plan)
    {:ok, d} = Deliveries.get(c.db, id)
    {:ok, native} = Deliveries.observation(c.db, id)
    refs = %{"patient_ref" => "Patient/one", "encounter_ref" => "Encounter/one"}

    {:ok, resource} =
      FhirClient.resource_checked(
        native,
        %{"system" => d.identifier_system, "value" => d.identifier_value},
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
        qualified: qualified,
        qualification_ref: if(qualified, do: "qualified-fixture-contract")
      })

    id
  end

  test "unsafe previous request stays unresolved despite one matching resource; pins never redirect",
       %{tmp_dir: root} do
    c = F.context(root)
    id = intent(c, false)
    {:ok, pinned} = Deliveries.get(c.db, id)
    assert {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    assert {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, claim)

    assert {:ok, "unresolved"} =
             Deliveries.record_attempt_outcome(c.db, claim, {:unknown, :timeout})

    assert {:ok, "unresolved"} = reconcile(c, id, {:matched, "Observation/one"})
    assert {:ok, "unresolved"} = Deliveries.remediate(c.db, id, "clinician")
    assert {:error, :unsafe_dispatch} = Deliveries.claim_delivery(c.db, id)
    assert {:ok, afterward} = Deliveries.get(c.db, id)
    assert afterward.fingerprint == pinned.fingerprint
    assert afterward.destination == pinned.destination
    assert afterward.identifier_value == pinned.identifier_value

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE outbox_deliveries SET destination='http://elsewhere.invalid/fhir' WHERE id=$1",
        [id]
      )
    end
  end

  # This adapter represents an independently authenticated audit fixture. It
  # does not accept a caller's claimed verification bit; only the exact
  # expected audit reference established by the fixture is admitted.
  defmodule AuditFixture do
    def qualified?("http://example.invalid/fhir"), do: true
    def qualified?(_), do: false

    def verify(_intent, _attempt, evidence) do
      case Application.get_env(:mf_store, :audit_fixture) do
        {^evidence, proof} -> {:ok, proof}
        _ -> {:error, :unverified}
      end
    end
  end

  test "only exact qualified audit can settle unknown and rearm an exhausted delivery", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, false)
    assert {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    assert {:ok, _} = Deliveries.before_dispatch(c.db, claim)

    assert {:ok, "unresolved"} =
             Deliveries.record_attempt_outcome(c.db, claim, {:unknown, :timeout})

    assert {:error, :settlement_proof_unavailable} =
             Deliveries.settle_attempt(c.db, id, claim.attempt_id, "clinician", %{verified: true})

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE outbox_deliveries SET executions=5,next_due_at=NULL WHERE id=$1",
      [id]
    )

    assert {:ok, %{executions: 5}} = Deliveries.get(c.db, id)
    assert {:ok, snapshot} = Deliveries.reconciliation_snapshot(c.db, id)

    proof = %{
      "delivery_id" => id,
      "destination" => claim.destination,
      "observation" => claim.observation,
      "identifier_system" => claim.identifier_system,
      "identifier_value" => claim.identifier_value,
      "fingerprint" => claim.fingerprint,
      "attempt_id" => claim.attempt_id,
      "token" => claim.token,
      "result_ordinal" => snapshot.ordinal,
      "history_ordinal" => snapshot.ordinal,
      "outcome" => "noncommitted",
      "remote_ref" => nil,
      "audit_ref" => "audit-fixture-ref",
      "evidence_digest" => MedEx.Serialization.sha256("fixture authenticated noncommit")
    }

    keys = [:delivery_settlement_verifier, :delivery_settlement_operators, :audit_fixture]
    original = Map.new(keys, &{&1, Application.fetch_env(:mf_store, &1)})

    on_exit(fn ->
      Enum.each(original, fn
        {key, {:ok, value}} -> Application.put_env(:mf_store, key, value)
        {key, :error} -> Application.delete_env(:mf_store, key)
      end)
    end)

    Application.put_env(:mf_store, :delivery_settlement_verifier, AuditFixture)
    Application.put_env(:mf_store, :delivery_settlement_operators, ["clinician"])

    Application.put_env(
      :mf_store,
      :audit_fixture,
      {"audit-fixture", Map.put(proof, "destination", "other")}
    )

    assert {:error, :settlement_proof_mismatch} =
             Deliveries.settle_attempt(c.db, id, claim.attempt_id, "clinician", "audit-fixture")

    Application.put_env(:mf_store, :audit_fixture, {"audit-fixture", proof})

    assert {:ok, "retryable"} =
             Deliveries.settle_attempt(c.db, id, claim.attempt_id, "clinician", "audit-fixture")

    assert {:ok, "retryable"} =
             Deliveries.settle_attempt(c.db, id, claim.attempt_id, "clinician", "audit-fixture")

    assert {:ok, %{executions: 0}} = Deliveries.get(c.db, id)
    assert {:ok, next} = Deliveries.claim_delivery(c.db, id)
    refute next.attempt_id == claim.attempt_id

    # Exact historical proof replay must not mutate a newly claimed attempt.
    assert {:ok, current} = Deliveries.get(c.db, id)
    history_sql = "SELECT * FROM delivery_attempts WHERE delivery_id=$1 ORDER BY ordinal"
    history = AcquisitionSessions.rows(c.db, history_sql, [id])

    assert {:ok, "dispatching"} =
             Deliveries.settle_attempt(c.db, id, claim.attempt_id, "clinician", "audit-fixture")

    assert {:ok, ^current} = Deliveries.get(c.db, id)
    assert ^history = AcquisitionSessions.rows(c.db, history_sql, [id])
  end

  test "audit for an earlier unknown send cannot settle after a later possible effect", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, true)
    {:ok, first} = Deliveries.claim_delivery(c.db, id)
    {:ok, _} = Deliveries.before_dispatch(c.db, first)

    assert {:ok, "retryable"} =
             Deliveries.record_attempt_outcome(c.db, first, {:unknown, :timeout})

    {:ok, prior} = Deliveries.reconciliation_snapshot(c.db, id)

    {:ok, second} = Deliveries.claim_delivery(c.db, id)
    {:ok, _} = Deliveries.before_dispatch(c.db, second)

    assert {:ok, "retryable"} =
             Deliveries.record_attempt_outcome(c.db, second, {:unknown, :timeout})

    {:ok, latest} = Deliveries.reconciliation_snapshot(c.db, id)

    keys = [:delivery_settlement_verifier, :delivery_settlement_operators, :audit_fixture]
    original = Map.new(keys, &{&1, Application.fetch_env(:mf_store, &1)})

    on_exit(fn ->
      Enum.each(original, fn
        {key, {:ok, value}} -> Application.put_env(:mf_store, key, value)
        {key, :error} -> Application.delete_env(:mf_store, key)
      end)
    end)

    Application.put_env(:mf_store, :delivery_settlement_verifier, AuditFixture)
    Application.put_env(:mf_store, :delivery_settlement_operators, ["clinician"])
    history_sql = "SELECT * FROM delivery_attempts WHERE delivery_id=$1 ORDER BY ordinal"
    history = AcquisitionSessions.rows(c.db, history_sql, [id])

    for {outcome, remote_ref} <- [{"matched", "Observation/one"}, {"noncommitted", nil}] do
      proof = %{
        "delivery_id" => id,
        "destination" => first.destination,
        "observation" => first.observation,
        "identifier_system" => first.identifier_system,
        "identifier_value" => first.identifier_value,
        "fingerprint" => first.fingerprint,
        "attempt_id" => first.attempt_id,
        "token" => first.token,
        "result_ordinal" => prior.ordinal,
        "history_ordinal" => prior.ordinal,
        "outcome" => outcome,
        "remote_ref" => remote_ref,
        "audit_ref" => "later-history-fixture",
        "evidence_digest" => MedEx.Serialization.sha256("fixture authenticated audit")
      }

      Application.put_env(:mf_store, :audit_fixture, {"old-audit", proof})

      assert {:error, :stale_settlement} =
               Deliveries.settle_attempt(c.db, id, first.attempt_id, "clinician", "old-audit")

      Application.put_env(
        :mf_store,
        :audit_fixture,
        {"current-audit", Map.put(proof, "history_ordinal", latest.ordinal)}
      )

      assert {:error, :settlement_later_effect} =
               Deliveries.settle_attempt(c.db, id, first.attempt_id, "clinician", "current-audit")

      assert {:ok, ^latest} = Deliveries.reconciliation_snapshot(c.db, id)
      assert ^history = AcquisitionSessions.rows(c.db, history_sql, [id])
    end
  end

  test "signed production audit resolves the exact committed attempt without replay", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, false)
    assert {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    assert {:ok, _} = Deliveries.before_dispatch(c.db, claim)

    assert {:ok, "unresolved"} =
             Deliveries.record_attempt_outcome(c.db, claim, {:unknown, :timeout})

    assert {:ok, "unresolved"} = reconcile(c, id, {:matched, "Observation/one"})
    assert {:ok, snapshot} = Deliveries.reconciliation_snapshot(c.db, id)
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)

    settings = [
      {:mf_store, :delivery_settlement_verifier, MedFabric.Exam.DestinationAudit},
      {:mf_store, :delivery_settlement_operators, ["clinician"]},
      {:mf_exam, :destination_audit_authorities,
       %{claim.destination => %{public_key: public, qualification_ref: "fixture-qualified"}}}
    ]

    prior =
      Enum.map(settings, fn {app, key, _} -> {app, key, Application.fetch_env(app, key)} end)

    on_exit(fn ->
      Enum.each(prior, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)
    end)

    Enum.each(settings, fn {app, key, value} -> Application.put_env(app, key, value) end)

    statement = %{
      "format" => "medfabric.destination-audit.v1",
      "qualification_ref" => "fixture-qualified",
      "delivery_id" => id,
      "destination" => claim.destination,
      "observation" => claim.observation,
      "identifier_system" => claim.identifier_system,
      "identifier_value" => claim.identifier_value,
      "fingerprint" => claim.fingerprint,
      "attempt_id" => claim.attempt_id,
      "token" => claim.token,
      "result_ordinal" => Integer.to_string(snapshot.ordinal),
      "history_ordinal" => Integer.to_string(snapshot.ordinal),
      "outcome" => "matched",
      "remote_ref" => "Observation/one",
      "audit_ref" => "audit-fixture-final",
      "finality" => "committed_no_late_effect",
      "remote_count" => "1"
    }

    bytes = MedEx.CanonicalJSON.encode(statement)

    sig =
      :crypto.sign(:eddsa, :none, "medfabric.destination-audit.v1\n" <> bytes, [private, :ed25519])

    evidence = %{"statement" => Base.encode64(bytes), "signature" => Base.encode64(sig)}

    assert {:error, _} =
             MedFabric.Exam.settle_delivery(
               "other",
               id,
               claim.attempt_id,
               "clinician",
               evidence,
               c
             )

    assert {:error, :settlement_proof_unavailable} =
             Deliveries.settle_attempt(c.db, id, claim.attempt_id, "patient", evidence)

    assert {:ok, "confirmed"} =
             MedFabric.Exam.settle_delivery(
               "encounter",
               id,
               claim.attempt_id,
               "clinician",
               evidence,
               c
             )

    assert {:ok, "confirmed"} =
             MedFabric.Exam.settle_delivery(
               "encounter",
               id,
               claim.attempt_id,
               "clinician",
               evidence,
               c
             )

    assert {:ok, %{status: "confirmed", remote_ref: "Observation/one"}} = Deliveries.get(c.db, id)
    assert length(history(c, id)) == 4
    assert {:error, _} = Deliveries.claim_delivery(c.db, id)

    # Forged signature on valid statement must be rejected without mutating history.
    forged = %{evidence | "signature" => Base.encode64(:binary.copy(<<0>>, 64))}

    assert {:error, _} =
             MedFabric.Exam.settle_delivery(
               "encounter",
               id,
               claim.attempt_id,
               "clinician",
               forged,
               c
             )

    # Conflicting second signed proof on already-settled attempt must fail without mutating history.
    conflict_stmt = %{
      statement
      | "audit_ref" => "audit-conflict",
        "remote_ref" => "Observation/other"
    }

    conflict_bytes = MedEx.CanonicalJSON.encode(conflict_stmt)

    conflict_sig =
      :crypto.sign(:eddsa, :none, "medfabric.destination-audit.v1\n" <> conflict_bytes, [
        private,
        :ed25519
      ])

    conflict_evidence = %{
      "statement" => Base.encode64(conflict_bytes),
      "signature" => Base.encode64(conflict_sig)
    }

    assert {:error, :settlement_conflict} =
             MedFabric.Exam.settle_delivery(
               "encounter",
               id,
               claim.attempt_id,
               "clinician",
               conflict_evidence,
               c
             )

    assert length(history(c, id)) == 4
    assert {:ok, %{status: "confirmed", remote_ref: "Observation/one"}} = Deliveries.get(c.db, id)
  end

  test "settlement is refused while a delivery is actively dispatching", %{tmp_dir: root} do
    c = F.context(root)
    id = intent(c, false)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    {:ok, _} = Deliveries.before_dispatch(c.db, claim)

    assert {:error, _} =
             Deliveries.settle_attempt(
               c.db,
               id,
               claim.attempt_id,
               "clinician",
               %{
                 "audit_ref" => "audit-while-dispatching",
                 "outcome" => "noncommitted"
               }
             )

    assert {:ok, %{status: "dispatching"}} = Deliveries.get(c.db, id)
  end

  test "a GET result observed before a subsequent claim cannot project", %{tmp_dir: root} do
    c = F.context(root)
    id = intent(c, true)
    {:ok, first} = Deliveries.claim_delivery(c.db, id)
    {:ok, _} = Deliveries.before_dispatch(c.db, first)

    assert {:ok, "retryable"} =
             Deliveries.record_attempt_outcome(c.db, first, {:unknown, :timeout})

    {:ok, snapshot} = Deliveries.reconciliation_snapshot(c.db, id)
    {:ok, second} = Deliveries.claim_delivery(c.db, id)
    {:ok, _} = Deliveries.before_dispatch(c.db, second)

    assert {:ok, "retryable"} =
             Deliveries.record_attempt_outcome(c.db, second, {:unknown, :timeout})

    assert {:error, :stale_reconciliation} =
             Deliveries.reconcile(c.db, snapshot, {:matched, "Observation/stale"})

    assert {:ok, %{status: "retryable", remote_ref: nil}} = Deliveries.get(c.db, id)
  end

  test "expired claim cannot confirm or overwrite a current disposition", %{tmp_dir: root} do
    c = F.context(root)
    id = intent(c, false)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, claim)

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE outbox_deliveries SET lease_until=clock_timestamp()-interval '1 second' WHERE id=$1",
      [id]
    )

    assert {:error, :stale_attempt} =
             Deliveries.record_attempt_outcome(c.db, claim, {:matched, "Observation/one"})

    assert {:ok, :unresolved} = Deliveries.expire_claim(c.db, id)
    assert {:ok, %{status: "unresolved", remote_ref: nil}} = Deliveries.get(c.db, id)
    assert [_, _, [_, "result", "unknown", false, "claim_expired"]] = history(c, id)
    assert {:ok, :current} = Deliveries.expire_claim(c.db, id)
    assert length(history(c, id)) == 3

    assert {:error, :stale_attempt} =
             Deliveries.record_attempt_outcome(c.db, claim, {:noncommitted, :before_http})
  end

  test "claim-only expiry appends exact noncommit evidence and fences a late worker", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, false)
    {:ok, pinned} = Deliveries.get(c.db, id)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    assert {:ok, :current} = Deliveries.expire_claim(c.db, id)
    assert length(history(c, id)) == 1

    expire(c, id)
    assert {:ok, :retryable} = Deliveries.expire_claim(c.db, id)
    token = claim.token

    assert [
             [^token, "claim", "admitted", false, nil],
             [^token, "result", "noncommitted", false, "expired_before_send"]
           ] = history(c, id)

    assert {:ok, %{status: "retryable", token: nil, proof: %{"safe_confirmation" => false}}} =
             Deliveries.get(c.db, id)

    assert {:ok, :current} = Deliveries.expire_claim(c.db, id)
    assert length(history(c, id)) == 2
    assert {:error, :stale_attempt} = Deliveries.before_dispatch(c.db, claim)

    assert {:error, :stale_attempt} =
             Deliveries.record_attempt_outcome(c.db, claim, {:matched, "Observation/late"})

    assert {:ok, retry} = Deliveries.claim_delivery(c.db, id)
    assert {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, retry)
    assert {:error, :invalid_claim_history} = Deliveries.before_dispatch(c.db, retry)

    assert {:ok, "confirmed"} =
             Deliveries.record_attempt_outcome(c.db, retry, {:matched, "Observation/one"})

    assert {:ok, after_retry} = Deliveries.get(c.db, id)
    assert after_retry.resource_bytes == pinned.resource_bytes
    assert after_retry.destination == pinned.destination
    assert after_retry.qualification_ref == pinned.qualification_ref
  end

  test "qualified sent expiry remains unknown until legitimate reconciliation", %{tmp_dir: root} do
    c = F.context(root)
    id = intent(c, true)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, claim)
    expire(c, id)
    assert {:ok, :unresolved} = Deliveries.expire_claim(c.db, id)
    assert [_, _, [_, "result", "unknown", true, "claim_expired"]] = history(c, id)
    assert {:ok, %{proof: %{"safe_confirmation" => false}}} = Deliveries.get(c.db, id)
    assert {:ok, "confirmed"} = reconcile(c, id, {:matched, "Observation/one"})
  end

  test "missing, mismatched or terminal claim evidence is refused without historical repair", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, false)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)

    for field <- ["attempt_id", "claim_token"] do
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE outbox_deliveries SET " <> field <> "=$2 WHERE id=$1",
        [
          id,
          "corruption_fixture"
        ]
      )

      expire(c, id)
      assert {:error, :invalid_claim_history} = Deliveries.expire_claim(c.db, id)
      assert length(history(c, id)) == 1
      assert {:error, :stale_attempt} = Deliveries.before_dispatch(c.db, claim)

      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE outbox_deliveries SET attempt_id=$2,claim_token=$3 WHERE id=$1",
        [id, claim.attempt_id, claim.token]
      )
    end

    Postgrex.query!(
      Postgres.pool(c.db),
      "INSERT INTO delivery_attempts(delivery_id,attempt_id,token,stage,outcome,conditional_protected) VALUES($1,$2,$3,'result','unknown',false)",
      [id, claim.attempt_id, claim.token]
    )

    assert {:error, :invalid_claim_history} = Deliveries.expire_claim(c.db, id)
    assert [_, [_, "result", "unknown", false, nil]] = history(c, id)
    assert {:error, :unsafe_dispatch} = Deliveries.claim_delivery(c.db, id)
  end

  test "claim-only settlement cannot erase an older unknown effect in a corruption fixture", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, false)
    {:ok, old} = Deliveries.claim_delivery(c.db, id)
    {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, old)
    {:ok, "unresolved"} = Deliveries.record_attempt_outcome(c.db, old, {:unknown, :timeout})

    # This state cannot be admitted by claim_delivery/2: model an externally
    # corrupted current claim without rewriting the retained old history.
    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE outbox_deliveries SET status='dispatching',attempt_id='corrupt_current',claim_token='corrupt_token',lease_until=clock_timestamp()-interval '1 second' WHERE id=$1",
      [id]
    )

    Postgrex.query!(
      Postgres.pool(c.db),
      "INSERT INTO delivery_attempts(delivery_id,attempt_id,token,stage,outcome,conditional_protected) VALUES($1,'corrupt_current','corrupt_token','claim','admitted',false)",
      [id]
    )

    assert {:ok, :unresolved} = Deliveries.expire_claim(c.db, id)
    assert {:ok, "unresolved"} = reconcile(c, id, {:matched, "Observation/one"})
    assert {:error, :unsafe_dispatch} = Deliveries.claim_delivery(c.db, id)
  end

  test "claim-only retries preserve the five-delay scheduling cap", %{tmp_dir: root} do
    c = F.context(root)
    id = intent(c, false)

    for _ <- 1..6 do
      assert {:ok, _} = Deliveries.claim_delivery(c.db, id)
      expire(c, id)
      assert {:ok, :retryable} = Deliveries.expire_claim(c.db, id)
    end

    assert [[5, nil]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT executions,next_due_at FROM outbox_deliveries WHERE id=$1",
               [id]
             )

    assert length(history(c, id)) == 12
  end

  test "expiry winning the row lock prevents a late dispatch from admitting HTTP", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, false)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    expire(c, id)
    parent = self()

    expiry =
      Task.async(fn ->
        Postgrex.transaction(Postgres.pool(c.db), fn tx ->
          result = Deliveries.expire_claim(tx, id)
          send(parent, {:expiry_fenced, result})

          receive do
            :commit -> result
          end
        end)
      end)

    assert_receive {:expiry_fenced, {:ok, :retryable}}, 5_000

    sender =
      Task.async(fn ->
        case Deliveries.before_dispatch(c.db, claim) do
          {:ok, :ok} -> send(parent, :http_admitted)
          error -> error
        end
      end)

    send(expiry.pid, :commit)
    assert {:ok, {:ok, :retryable}} = Task.await(expiry)
    assert {:error, :stale_attempt} = Task.await(sender)
    refute_received :http_admitted
    assert [_, [_, "result", "noncommitted", false, "expired_before_send"]] = history(c, id)
  end

  test "a committed send winning the row lock remains a possible late HTTP effect", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, false)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    parent = self()

    sender =
      Task.async(fn ->
        Postgrex.transaction(Postgres.pool(c.db), fn tx ->
          assert {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(tx, claim)
          expire(%{c | db: tx}, id)
          send(parent, :send_recorded)

          receive do
            :commit -> :ok
          end
        end)
      end)

    assert_receive :send_recorded, 5_000
    expiry = Task.async(fn -> Deliveries.expire_claim(c.db, id) end)
    send(sender.pid, :commit)
    assert {:ok, :ok} = Task.await(sender)
    assert {:ok, :unresolved} = Task.await(expiry)
    assert [_, _, [_, "result", "unknown", false, "claim_expired"]] = history(c, id)
    assert {:ok, "unresolved"} = reconcile(c, id, {:matched, "Observation/one"})
  end

  defp expire(c, id) do
    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE outbox_deliveries SET lease_until=clock_timestamp()-interval '1 second' WHERE id=$1",
      [id]
    )
  end

  defp history(c, id) do
    AcquisitionSessions.rows(
      c.db,
      "SELECT token,stage,outcome,conditional_protected,evidence_ref FROM delivery_attempts WHERE delivery_id=$1 ORDER BY ordinal",
      [id]
    )
  end

  test "qualified protection covers delayed effects and exact matching confirmation is terminal",
       %{tmp_dir: root} do
    c = F.context(root)
    id = intent(c, true)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, claim)

    assert {:ok, "retryable"} =
             Deliveries.record_attempt_outcome(c.db, claim, {:unknown, :timeout})

    assert {:ok, "confirmed"} = reconcile(c, id, {:matched, "Observation/one"})

    assert {:ok,
            %{
              status: "confirmed",
              remote_ref: "Observation/one",
              proof: %{"safe_confirmation" => true}
            }} = Deliveries.get(c.db, id)

    assert {:error, :unsafe_dispatch} = Deliveries.claim_delivery(c.db, id)

    assert {:error, :already_confirmed} =
             Deliveries.record_attempt_outcome(c.db, claim, {:unknown, :late_failure})
  end

  test "unknown reconciliation preserves a conflict even with qualified retry protection", %{
    tmp_dir: root
  } do
    c = F.context(root)
    id = intent(c, true)
    {:ok, claim} = Deliveries.claim_delivery(c.db, id)
    {:ok, %{remaining_ms: _}} = Deliveries.before_dispatch(c.db, claim)

    assert {:ok, "conflict"} =
             Deliveries.record_attempt_outcome(
               c.db,
               claim,
               {:conflict, :conflicting_remote_record}
             )

    assert {:ok, "conflict"} = reconcile(c, id, {:unknown, :empty_search})
    assert {:error, :unsafe_dispatch} = Deliveries.claim_delivery(c.db, id)
    assert {:error, :not_remediable} = Deliveries.remediate(c.db, id, "clinician")

    assert {:ok, "confirmed"} =
             reconcile(c, id, {:matched, "Observation/reconciled"})

    assert {:ok, %{status: "confirmed", remote_ref: "Observation/reconciled"}} =
             Deliveries.get(c.db, id)
  end

  test "a native-valid value remains accepted when checked external representation is blocked", %{
    tmp_dir: root
  } do
    c = F.context(root)

    {:ok, body} =
      Evidence.pulse_rate(9_223_372_036_854_775_807, ~U[2026-11-24 12:00:00Z], "clinician")

    {:ok, _} = Records.put_manual(c.db, "encounter", "large_native", "clinician", body)
    {:ok, source} = Records.manual(c.db, "encounter", "large_native", "clinician")

    {:ok, plan} =
      Review.plan(
        source,
        "clinician",
        "review_large",
        %{"decision" => "accept"},
        DateTime.utc_now()
      )

    assert {:ok, %{observations: [id]}} = Records.accept_plan(c.db, plan)

    assert {:ok, :ok} =
             Encounters.open(c.db, %{
               "exam" => "encounter",
               "patient_actor" => "patient",
               "clinician_actor" => "clinician",
               "destination" => "http://example.invalid/fhir",
               "patient_ref" => "Patient/one",
               "encounter_ref" => "Encounter/one"
             })

    assert {:ok, :ok} = DeliveryWorker.run(c, id)
    assert {:ok, %{status: "blocked", resource: nil}} = Deliveries.get(c.db, id)
    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM reviews", [])
    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM observations", [])
  end
end
