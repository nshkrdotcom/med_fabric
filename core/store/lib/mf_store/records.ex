defmodule MedFabric.Store.Records do
  @moduledoc "Native evidence and atomic review, observation and delivery-intent persistence. No external mapping or network work."
  alias MedFabric.Domain.Evidence
  alias MedFabric.Store.AcquisitionSessions, as: S

  def member?(db, id, actor, role, access \\ :mutate)

  def member?(db, id, actor, role, access) when role in [:patient, :clinician] do
    case S.rows(
           db,
           "SELECT patient_actor,clinician_actor,closed_at FROM encounters WHERE id=$1",
           [id]
         ) do
      [[patient, clinician, closed]] ->
        actor == if(role == :patient, do: patient, else: clinician) and
          (access == :read or is_nil(closed))

      _ ->
        false
    end
  end

  def member?(_, _, _, _, _), do: false

  def put_manual(db, enc, id, actor, evidence) do
    S.encounter_scope(db, enc, fn tx ->
      S.authorize_encounter!(tx, enc, actor, :clinician, :mutate)
      S.writable!(tx)

      unless Evidence.validate(evidence) == :ok and
               evidence["provenance"]["actor"] == actor,
             do: S.abort(tx, :invalid_manual_evidence)

      digest = MedEx.Serialization.sha256(MedEx.CanonicalJSON.encode(evidence))
      {:ok, at, _} = DateTime.from_iso8601(evidence["effective_at"])

      case S.rows(tx, "SELECT encounter_id,actor,body FROM manual_evidence WHERE id=$1", [id]) do
        [[^enc, ^actor, ^evidence]] ->
          id

        [] ->
          S.rows(
            tx,
            "INSERT INTO manual_evidence(id,encounter_id,actor,effective_at,body,digest) VALUES($1,$2,$3,$4,$5,$6)",
            [id, enc, actor, at, evidence, digest]
          )

          id

        _ ->
          S.abort(tx, :manual_evidence_conflict)
      end
    end)
  end

  @doc "Record a pulse with a scoped stable request identity and a single server timestamp."
  def put_pulse(db, enc, actor, request_id, value) do
    if S.identifier?(request_id) do
      id = pulse_id(enc, actor, request_id)

      S.encounter_scope(db, enc, fn tx ->
        S.authorize_encounter!(tx, enc, actor, :clinician, :read)

        put_pulse_in_scope(tx, enc, actor, id, value)
      end)
    else
      {:error, :invalid_request_id}
    end
  end

  defp put_pulse_in_scope(tx, enc, actor, id, value) do
    case S.rows(tx, "SELECT encounter_id,actor,body,digest FROM manual_evidence WHERE id=$1", [id]) do
      [[^enc, ^actor, body, digest]] ->
        with :ok <- Evidence.validate(body),
             true <- MedEx.Serialization.digest(body) == digest,
             {:ok, at, 0} <- DateTime.from_iso8601(body["effective_at"]),
             {:ok, ^body} <- Evidence.pulse_rate(value, at, actor) do
          id
        else
          _ -> S.abort(tx, :manual_request_conflict)
        end

      [] ->
        insert_pulse(tx, enc, actor, id, value)

      _ ->
        S.abort(tx, :manual_request_conflict)
    end
  end

  defp insert_pulse(tx, enc, actor, id, value) do
    S.authorize_encounter!(tx, enc, actor, :clinician, :mutate)
    S.writable!(tx)
    [[at]] = S.rows(tx, "SELECT clock_timestamp()", [])

    with {:ok, body} <- Evidence.pulse_rate(value, at, actor),
         true <- Evidence.validate(body) == :ok do
      S.rows(
        tx,
        "INSERT INTO manual_evidence(id,encounter_id,actor,effective_at,body,digest) VALUES($1,$2,$3,$4,$5,$6)",
        [id, enc, actor, at, body, MedEx.Serialization.digest(body)]
      )

      id
    else
      false -> S.abort(tx, :invalid_manual_evidence)
      {:error, reason} -> S.abort(tx, reason)
    end
  end

  def pulse_status(db, enc, actor, request_id) do
    if S.identifier?(request_id) do
      id = pulse_id(enc, actor, request_id)

      S.encounter_scope(db, enc, fn tx ->
        S.authorize_encounter!(tx, enc, actor, :clinician, :read, :share)
        pulse_status_in_scope(tx, enc, actor, id)
      end)
    else
      {:error, :invalid_request_id}
    end
  end

  defp pulse_status_in_scope(tx, enc, actor, id) do
    case S.rows(
           tx,
           "SELECT actor,body,digest FROM manual_evidence WHERE encounter_id=$1 AND id=$2",
           [enc, id]
         ) do
      [[^actor, body, digest]] ->
        unless Evidence.validate(body) == :ok and MedEx.Serialization.digest(body) == digest,
          do: S.abort(tx, :invalid_manual_evidence)

        %{id: id, evidence: body}

      [] ->
        :missing

      _ ->
        S.abort(tx, :manual_request_conflict)
    end
  end

  defp pulse_id(enc, actor, request_id),
    do: MedEx.Serialization.digest(["medfabric.manual.v3", enc, actor, request_id])

  def manual(db, enc, id, actor) do
    S.encounter_scope(db, enc, fn tx ->
      S.authorize_encounter!(tx, enc, actor, :clinician, :read, :share)

      case S.rows(tx, "SELECT body,digest FROM manual_evidence WHERE encounter_id=$1 AND id=$2", [
             enc,
             id
           ]) do
        [[body, digest]] ->
          %{
            kind: :manual,
            id: id,
            encounter: enc,
            body: body,
            digest: digest,
            verified: MedEx.Serialization.sha256(MedEx.CanonicalJSON.encode(body)) == digest
          }

        _ ->
          S.abort(tx, :unknown_evidence)
      end
    end)
  end

  def accept_plan(db, plan) do
    enc = plan.source.encounter

    S.encounter_scope(db, enc, fn tx ->
      S.authorize_encounter!(tx, enc, plan.actor, :clinician, :read)

      case S.rows(
             tx,
             "SELECT id,request_content FROM reviews WHERE encounter_id=$1 AND actor=$2 AND request_id=$3 FOR UPDATE",
             [enc, plan.actor, plan.request_id]
           ) do
        [[id, content]] when content == plan.request ->
          outcome(tx, id)

        [] ->
          accept_source_plan(tx, enc, plan)

        _ ->
          S.abort(tx, :request_conflict)
      end
    end)
  end

  defp accept_source_plan(tx, enc, plan) do
    case source_review(tx, plan.source) do
      [[id, content]] when content == plan.request ->
        outcome(tx, id)

      [] ->
        S.authorize_encounter!(tx, enc, plan.actor, :clinician, :mutate)
        S.writable!(tx)
        verify_source!(tx, plan.source)
        insert_decision(tx, plan)

      _ ->
        S.abort(tx, :review_conflict)
    end
  end

  @doc "Read the actual immutable decision for an exact source digest, without creating a new intent."
  def review_for_source(db, enc, actor, kind, id, digest) when kind in [:manual, :acquisition] do
    S.encounter_scope(db, enc, fn tx ->
      S.authorize_encounter!(tx, enc, actor, :clinician, :read, :share)

      case source_review(tx, %{kind: kind, id: id, encounter: enc, digest: digest}) do
        [[decision, content]] ->
          Map.merge(outcome(tx, decision), %{actor: content["actor"], choice: content["choice"]})

        [] ->
          :missing
      end
    end)
  end

  defp source_review(tx, %{kind: :manual, id: id, encounter: enc, digest: digest}),
    do:
      S.rows(
        tx,
        "SELECT id,request_content FROM reviews WHERE encounter_id=$1 AND manual_id=$2 AND manual_digest=$3",
        [enc, id, digest]
      )

  defp source_review(tx, %{kind: :acquisition, id: id, encounter: enc, digest: digest}),
    do:
      S.rows(
        tx,
        "SELECT id,request_content FROM reviews WHERE encounter_id=$1 AND acquisition_id=$2 AND manifest_digest=$3",
        [enc, id, digest]
      )

  defp verify_source!(tx, %{kind: :manual, id: id, encounter: enc, digest: digest, body: body}) do
    unless S.rows(
             tx,
             "SELECT body FROM manual_evidence WHERE encounter_id=$1 AND id=$2 AND digest=$3 FOR SHARE",
             [enc, id, digest]
           ) == [[body]], do: S.abort(tx, :evidence_changed)

    unless S.rows(tx, "SELECT id FROM reviews WHERE manual_id=$1", [id]) == [],
      do: S.abort(tx, :review_conflict)
  end

  defp verify_source!(tx, %{
         kind: :acquisition,
         id: id,
         encounter: enc,
         digest: digest,
         body: body
       }) do
    unless S.rows(
             tx,
             "SELECT body FROM acquisition_manifests WHERE encounter_id=$1 AND acquisition_id=$2 AND digest=$3 AND octet_length(body::text)<=$4 FOR SHARE",
             [enc, id, digest, S.manifest_body_limit()]
           ) == [[body]], do: S.abort(tx, :evidence_changed)

    unless S.rows(tx, "SELECT id FROM reviews WHERE acquisition_id=$1", [id]) == [],
      do: S.abort(tx, :review_conflict)
  end

  defp insert_decision(tx, p) do
    enc = p.source.encounter

    {acq, manifest, manual, manual_digest} =
      if p.source.kind == :manual,
        do: {nil, nil, p.source.id, p.source.digest},
        else: {p.source.id, p.source.digest, nil, nil}

    if p.repeat_id do
      [[kind, principal, profile]] =
        S.rows(
          tx,
          "SELECT source_kind,principal,profile FROM acquisitions WHERE id=$1 FOR UPDATE",
          [acq]
        )

      S.rows(
        tx,
        "INSERT INTO acquisitions(id,encounter_id,source_kind,principal,profile,state,parent_acquisition_id,artifact_key) VALUES($1,$2,$3,$4,$5,'reserved',$6,$7)",
        [p.repeat_id, enc, kind, principal, profile, acq, MedEx.Serialization.sha256(p.repeat_id)]
      )
    end

    S.rows(
      tx,
      "INSERT INTO reviews(id,encounter_id,actor,request_id,request_content,request_digest,choice,decided_at,acquisition_id,manifest_digest,manual_id,manual_digest,repeat_id) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)",
      [
        p.decision_id,
        enc,
        p.actor,
        p.request_id,
        p.request,
        p.request_digest,
        p.choice,
        p.decided_at,
        acq,
        manifest,
        manual,
        manual_digest,
        p.repeat_id
      ]
    )

    [[uuid]] =
      S.rows(tx, "SELECT deployment_uuid::text FROM deployment_identity WHERE singleton", [])

    Enum.each(p.observations, fn observation ->
      {:ok, at, _} = DateTime.from_iso8601(observation["effective_at"])

      S.rows(
        tx,
        "INSERT INTO observations(id,encounter_id,decision_id,actor,effective_at,body,digest) VALUES($1,$2,$3,$4,$5,$6,$7)",
        [observation["id"], enc, p.decision_id, p.actor, at, observation, observation["digest"]]
      )

      if observation["export_required"] do
        S.rows(
          tx,
          "INSERT INTO outbox_deliveries(id,encounter_id,observation_id,identifier_system,identifier_value) VALUES($1,$2,$1,$3,$1)",
          [observation["id"], enc, "urn:uuid:" <> uuid]
        )
      end
    end)

    outcome(tx, p.decision_id)
  end

  defp outcome(tx, id) do
    [[at, repeat]] = S.rows(tx, "SELECT decided_at,repeat_id FROM reviews WHERE id=$1", [id])

    observations =
      for [oid] <-
            S.rows(tx, "SELECT id FROM observations WHERE decision_id=$1 ORDER BY id", [id]),
          do: oid

    %{decision_id: id, decided_at: at, observations: observations, repeat_id: repeat}
  end

  def list(db, enc, actor) do
    S.encounter_scope(db, enc, fn tx ->
      S.authorize_encounter!(tx, enc, actor, :clinician, :read, :share)

      for [id, body, digest, decision, observation, status, remote] <-
            S.rows(
              tx,
              "SELECT m.id,m.body,m.digest,r.id,o.id,d.status,d.remote_ref FROM manual_evidence m LEFT JOIN reviews r ON r.manual_id=m.id LEFT JOIN observations o ON o.decision_id=r.id LEFT JOIN outbox_deliveries d ON d.observation_id=o.id WHERE m.encounter_id=$1 ORDER BY m.effective_at DESC LIMIT 100",
              [enc]
            ),
          do: %{
            id: id,
            evidence: body,
            digest: digest,
            decision: decision,
            observation: observation,
            status: status,
            remote: remote
          }
    end)
  end
end
