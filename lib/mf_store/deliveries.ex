defmodule MedFabric.Store.Deliveries do
  @moduledoc "Pinned native outbox and separate dispatch/confirmation predicates. Claims fence SQL completion, never HTTP."
  alias MedFabric.Store.AcquisitionSessions, as: S
  @delays [5, 30, 120, 600, 1800]
  @fields "id,encounter_id,observation_id,identifier_system,identifier_value,status,destination,references_json,mapping_version,resource,resource_bytes,fingerprint,conditional_qualified,qualification_ref,claim_token,attempt_id,lease_until,remote_ref,executions,proof"
  @keys ~w(id encounter observation identifier_system identifier_value status destination refs mapping_version resource resource_bytes fingerprint conditional_qualified qualification_ref token attempt_id lease_until remote_ref executions proof)a

  def get(db, id) do
    case S.rows(db, "SELECT " <> @fields <> " FROM outbox_deliveries WHERE id=$1", [id]) do
      [row] -> {:ok, Map.new(Enum.zip(@keys, row))}
      _ -> {:error, :intent_missing}
    end
  end

  def due(db, limit \\ 4),
    do:
      for(
        [id] <-
          S.rows(
            db,
            "SELECT id FROM outbox_deliveries WHERE next_due_at<=clock_timestamp() AND status IN ('pending','ready','retryable','unresolved','dispatching') ORDER BY next_due_at,id LIMIT $1",
            [min(limit, 4)]
          ),
        do: id
      )

  def observation(db, id) do
    case S.rows(db, "SELECT body FROM observations WHERE id=$1", [id]) do
      [[body]] -> {:ok, body}
      _ -> {:error, :observation_missing}
    end
  end

  def defer_failure(db, id) do
    locked(db, id, fn tx, d ->
      S.writable!(tx)
      # Only scheduling changes. An exception is not evidence of noncommit and
      # must not clear a live lease, alter attempt history or consume retries.
      S.rows(
        tx,
        "UPDATE outbox_deliveries SET next_due_at=GREATEST(clock_timestamp()+interval '5 seconds',lease_until) WHERE id=$1 AND next_due_at<=clock_timestamp() AND status IN ('pending','ready','retryable','unresolved','dispatching')",
        [d.id]
      )

      :ok
    end)
  end

  def dispatch_allowed?(attempts, qualified) when is_list(attempts) do
    attempts == [] or Enum.all?(attempts, &settled_noncommit?/1) or
      (qualified and Enum.all?(attempts, &(&1.protected or settled_noncommit?(&1))))
  end

  def confirmation_allowed?(attempts, qualified) when is_list(attempts),
    do:
      Enum.all?(attempts, fn attempt ->
        attempt.outcome in ["noncommitted", "matched", "settled"] or
          (qualified and attempt.protected)
      end)

  defp settled_noncommit?(attempt), do: attempt.outcome == "noncommitted"

  def save_mapping(db, id, mapping) do
    locked(db, id, fn tx, d ->
      S.writable!(tx)

      unless d.status in ["pending", "blocked"] and is_nil(d.fingerprint) and
               attempts(tx, id) == [],
             do: S.abort(tx, :mapping_pinned)

      unless is_binary(mapping.bytes) and byte_size(mapping.bytes) <= 1_048_576 and
               MedEx.Serialization.sha256(mapping.bytes) == mapping.fingerprint and
               mapping.resource["identifier"] == [
                 %{"system" => d.identifier_system, "value" => d.identifier_value}
               ],
             do: S.abort(tx, :invalid_mapping_identity)

      S.rows(
        tx,
        "UPDATE outbox_deliveries SET destination=$2,references_json=$3,mapping_version=$4,resource=$5,resource_bytes=$6,fingerprint=$7,conditional_qualified=$8,qualification_ref=$9,status='ready',last_error=NULL,next_due_at=clock_timestamp() WHERE id=$1",
        [
          id,
          mapping.destination,
          mapping.refs,
          mapping.version,
          mapping.resource,
          mapping.bytes,
          mapping.fingerprint,
          mapping.qualified,
          mapping.qualification_ref
        ]
      )

      :ok
    end)
  end

  def block_preparation(db, id, code),
    do:
      locked(db, id, fn tx, d ->
        S.writable!(tx)

        unless d.status in ["pending", "blocked"] and is_nil(d.fingerprint),
          do: S.abort(tx, :mapping_pinned)

        S.rows(
          tx,
          "UPDATE outbox_deliveries SET status='blocked',last_error=$2,next_due_at=NULL WHERE id=$1",
          [id, safe_code(code)]
        )

        :ok
      end)

  def claim_delivery(db, id) do
    locked(db, id, fn tx, d ->
      S.writable!(tx)
      prior = attempts(tx, id)

      unless d.status in ["ready", "retryable"] and
               dispatch_allowed?(prior, d.conditional_qualified),
             do: S.abort(tx, :unsafe_dispatch)

      token = S.nonce()
      attempt = S.nonce()

      S.rows(
        tx,
        "UPDATE outbox_deliveries SET status='dispatching',claim_token=$2,attempt_id=$3,lease_until=clock_timestamp()+interval '15 seconds',next_due_at=clock_timestamp()+interval '15 seconds' WHERE id=$1",
        [id, token, attempt]
      )

      append(tx, id, attempt, token, "claim", "admitted", d.conditional_qualified, nil)
      %{d | status: "dispatching", token: token, attempt_id: attempt}
    end)
  end

  def before_dispatch(db, claim) do
    locked(db, claim.id, fn tx, d ->
      S.writable!(tx)
      require_claim!(tx, d, claim)
      unless claim_history(tx, d) == :claim_only, do: S.abort(tx, :invalid_claim_history)

      unless is_binary(d.resource_bytes) and
               MedEx.Serialization.sha256(d.resource_bytes) == d.fingerprint,
             do: S.abort(tx, :pinned_resource_corrupt)

      prior = Enum.reject(attempts(tx, d.id), &(&1.id == claim.attempt_id))
      unless dispatch_allowed?(prior, d.conditional_qualified), do: S.abort(tx, :unsafe_dispatch)

      [[remaining_ms]] =
        S.rows(
          tx,
          "SELECT GREATEST(0,FLOOR(EXTRACT(EPOCH FROM (lease_until-clock_timestamp()))*1000))::integer FROM outbox_deliveries WHERE id=$1",
          [d.id]
        )

      if remaining_ms < 3500, do: S.abort(tx, :lease_too_short)

      append(
        tx,
        d.id,
        claim.attempt_id,
        claim.token,
        "send",
        "possible_send",
        d.conditional_qualified,
        nil
      )

      %{
        remaining_ms: remaining_ms,
        claim: %{d | token: claim.token, attempt_id: claim.attempt_id}
      }
    end)
  end

  def record_attempt_outcome(db, claim, outcome) do
    locked(db, claim.id, fn tx, d ->
      S.writable!(tx)
      if d.status == "confirmed", do: S.abort(tx, :already_confirmed)
      require_claim!(tx, d, claim)
      unless claim_history(tx, d) == :sent, do: S.abort(tx, :invalid_claim_history)

      {fact, ref, code} = classify_outcome(outcome)

      append(
        tx,
        d.id,
        claim.attempt_id,
        claim.token,
        "result",
        fact,
        d.conditional_qualified,
        code
      )

      prior = attempts(tx, d.id)

      status = attempt_status(fact, code, prior, d.conditional_qualified)

      proof = %{
        "safe_confirmation" => status == "confirmed",
        "basis" =>
          if(d.conditional_qualified,
            do: "qualified_conditional_create",
            else: "all_effects_settled"
          ),
        "attempt" => claim.attempt_id
      }

      persist_outcome(tx, d, status, ref, proof, code)
      status
    end)
  end

  defp classify_outcome(outcome) do
    case outcome do
      {:matched, remote} when is_binary(remote) ->
        {"matched", remote, nil}

      {:noncommitted, reason} when reason in [:before_http, :qualified_remote_noncommit] ->
        {"noncommitted", nil, to_string(reason)}

      {:permanent_noncommit, reason}
      when reason in [:before_http, :qualified_remote_noncommit] ->
        {"noncommitted", nil, "permanent_noncommit"}

      {:conflict, reason} ->
        {"conflict", nil, safe_code(reason)}

      _ ->
        {"unknown", nil, "outcome_unknown"}
    end
  end

  defp attempt_status(fact, code, prior, qualified) do
    cond do
      fact == "conflict" ->
        "conflict"

      fact == "matched" and confirmation_allowed?(prior, qualified) ->
        "confirmed"

      code == "permanent_noncommit" and Enum.all?(prior, &settled_noncommit?/1) ->
        "blocked"

      dispatch_allowed?(prior, qualified) ->
        "retryable"

      true ->
        "unresolved"
    end
  end

  def expire_claim(db, id),
    do:
      locked(db, id, fn tx, d ->
        S.writable!(tx)

        if d.status == "dispatching" and
             S.rows(
               tx,
               "SELECT lease_until IS NULL OR lease_until<=clock_timestamp() FROM outbox_deliveries WHERE id=$1",
               [id]
             ) == [[true]] do
          expire_attempt(tx, d)
        else
          :current
        end
      end)

  defp expire_attempt(tx, d) do
    {fact, code} =
      case claim_history(tx, d) do
        :claim_only -> {"noncommitted", "expired_before_send"}
        :sent -> {"unknown", "claim_expired"}
        # An expired token is already fenced by require_claim!/3. Retain this
        # release-blocking corruption for explicit reconciliation; never repair
        # an immutable terminal row or infer noncommit from missing history.
        :invalid -> S.abort(tx, :invalid_claim_history)
      end

    append(tx, d.id, d.attempt_id, d.token, "result", fact, d.conditional_qualified, code)

    status =
      if fact == "noncommitted" and dispatch_allowed?(attempts(tx, d.id), d.conditional_qualified),
        do: "retryable",
        else: "unresolved"

    persist_outcome(
      tx,
      d,
      status,
      nil,
      %{"safe_confirmation" => false, "basis" => "expired_claim", "attempt" => d.attempt_id},
      code
    )

    if status == "retryable", do: :retryable, else: :unresolved
  end

  defp claim_history(tx, d) do
    rows =
      S.rows(
        tx,
        "SELECT token,stage,outcome,conditional_protected,evidence_ref FROM delivery_attempts WHERE delivery_id=$1 AND attempt_id=$2 ORDER BY ordinal",
        [d.id, d.attempt_id]
      )

    claim = [d.token, "claim", "admitted", d.conditional_qualified, nil]
    send = [d.token, "send", "possible_send", d.conditional_qualified, nil]

    cond do
      not is_binary(d.token) or not is_binary(d.attempt_id) -> :invalid
      d.conditional_qualified and not is_binary(d.qualification_ref) -> :invalid
      rows == [claim] -> :claim_only
      rows == [claim, send] -> :sent
      true -> :invalid
    end
  end

  @doc "Snapshot the pinned intent and immutable history before external reconciliation."
  def reconciliation_snapshot(db, id) do
    locked(db, id, fn tx, d ->
      unless d.status in ["unresolved", "conflict", "retryable"],
        do: S.abort(tx, :not_reconcilable)

      %{intent: d, ordinal: history_ordinal(tx, id)}
    end)
  end

  def reconcile(db, %{intent: observed, ordinal: ordinal}, result) do
    id = observed.id

    locked(db, id, fn tx, d ->
      S.writable!(tx)

      unless d.status in ["unresolved", "conflict", "retryable"],
        do: S.abort(tx, :not_reconcilable)

      unless d == observed and history_ordinal(tx, id) == ordinal,
        do: S.abort(tx, :stale_reconciliation)

      history = attempts(tx, id)

      {status, remote} = reconciliation_status(result, history, d)

      proof = %{
        "safe_confirmation" => status == "confirmed",
        "basis" =>
          if(d.conditional_qualified,
            do: "qualified_conditional_create",
            else: "all_effects_settled"
          )
      }

      persist_outcome(
        tx,
        d,
        status,
        remote,
        proof,
        reconciliation_error(status, result)
      )

      status
    end)
  end

  defp reconciliation_error("confirmed", _), do: nil
  defp reconciliation_error(_, {:matched, _}), do: "matched_but_unproved"
  defp reconciliation_error(_, _), do: "reconciliation_incomplete"

  defp history_ordinal(tx, id) do
    [[ordinal]] =
      S.rows(tx, "SELECT COALESCE(max(ordinal),0) FROM delivery_attempts WHERE delivery_id=$1", [
        id
      ])

    ordinal
  end

  defp reconciliation_status(result, history, d) do
    case result do
      {:matched, ref} when is_binary(ref) ->
        if confirmation_allowed?(history, d.conditional_qualified),
          do: {"confirmed", ref},
          else: {unconfirmed_status(d), nil}

      {:conflict, _} ->
        {"conflict", nil}

      _ ->
        cond do
          d.status == "conflict" -> {"conflict", nil}
          dispatch_allowed?(history, d.conditional_qualified) -> {"retryable", nil}
          true -> {"unresolved", nil}
        end
    end
  end

  defp unconfirmed_status(%{status: "conflict"}), do: "conflict"
  defp unconfirmed_status(_), do: "unresolved"

  def remediate(db, id, actor) do
    locked(db, id, fn tx, d ->
      S.writable!(tx)
      S.authorize_encounter!(tx, d.encounter, actor, :clinician, :read)
      unless d.status in ["blocked", "retryable", "unresolved"], do: S.abort(tx, :not_remediable)

      state =
        cond do
          is_nil(d.fingerprint) -> "pending"
          dispatch_allowed?(attempts(tx, id), d.conditional_qualified) -> "retryable"
          true -> "unresolved"
        end

      S.rows(
        tx,
        "UPDATE outbox_deliveries SET status=$2,next_due_at=clock_timestamp(),executions=0 WHERE id=$1",
        [id, state]
      )

      state
    end)
  end

  @doc """
  Settle one immutable attempt using independently verified remote audit evidence.

  The input is evidence for the configured destination-specific verifier, NOT a
  verified flag supplied by a web client. The verifier runs outside the SQL
  transaction. No verifier or approved operator means no settlement authority.
  """
  def settle_attempt(db, id, attempt_id, actor, evidence) do
    with true <- S.identifier?(actor) and S.identifier?(attempt_id),
         true <- approved_operator?(actor),
         {:ok, d} <- get(db, id),
         {:ok, :ok} <- authorize(db, id, d.encounter, actor),
         {:ok, proof} <- verify_settlement_evidence(d, attempt_id, evidence) do
      settle_verified_attempt(db, id, attempt_id, actor, proof)
    else
      _ -> {:error, :settlement_proof_unavailable}
    end
  end

  defp settle_verified_attempt(db, id, attempt_id, actor, proof) do
    locked(db, id, fn tx, current ->
      S.writable!(tx)
      unless approved_operator?(actor), do: S.abort(tx, :settlement_unauthorized)
      S.authorize_encounter!(tx, current.encounter, actor, :clinician, :read)
      require_exact_proof!(tx, current, attempt_id, proof)
      settle_locked(tx, current, attempt_id, actor, proof)
    end)
  end

  defp approved_operator?(actor),
    do: actor in Application.get_env(:mf_store, :delivery_settlement_operators, [])

  defp verify_settlement_evidence(d, attempt_id, evidence) do
    # A trusted installation must explicitly configure and qualify this module
    # for the pinned destination. The default has no verifier, hence GET-only.
    with module when is_atom(module) and not is_nil(module) <-
           Application.get_env(:mf_store, :delivery_settlement_verifier),
         true <- module.qualified?(d.destination),
         {:ok, proof} when is_map(proof) <- module.verify(d, attempt_id, evidence),
         true <- valid_settlement_proof?(proof) do
      {:ok, proof}
    else
      _ -> {:error, :settlement_proof_unavailable}
    end
  rescue
    _ -> {:error, :settlement_proof_unavailable}
  catch
    _, _ -> {:error, :settlement_proof_unavailable}
  end

  defp valid_settlement_proof?(p) do
    required =
      ~w(delivery_id destination observation identifier_system identifier_value fingerprint attempt_id token result_ordinal history_ordinal outcome remote_ref audit_ref evidence_digest)

    Enum.sort(Map.keys(p)) == Enum.sort(required) and
      Enum.all?(
        ~w(delivery_id destination observation identifier_system identifier_value fingerprint attempt_id token audit_ref evidence_digest),
        &proof_string?(p[&1])
      ) and
      MedEx.ContractRules.digest?(p["evidence_digest"]) and valid_proof_ordinals?(p) and
      valid_proof_outcome?(p["outcome"], p["remote_ref"])
  end

  defp proof_string?(value), do: is_binary(value) and byte_size(value) in 1..4096

  defp valid_proof_ordinals?(%{"result_ordinal" => result, "history_ordinal" => history}),
    do: is_integer(result) and result > 0 and is_integer(history) and history >= result

  defp valid_proof_outcome?("noncommitted", nil), do: true
  defp valid_proof_outcome?("matched", ref), do: proof_string?(ref)
  defp valid_proof_outcome?(_, _), do: false

  defp require_exact_proof!(tx, d, attempt_id, p) do
    expected = %{
      "delivery_id" => d.id,
      "destination" => d.destination,
      "observation" => d.observation,
      "identifier_system" => d.identifier_system,
      "identifier_value" => d.identifier_value,
      "fingerprint" => d.fingerprint,
      "attempt_id" => attempt_id
    }

    unless Map.take(p, Map.keys(expected)) == expected and is_binary(d.resource_bytes) and
             MedEx.Serialization.sha256(d.resource_bytes) == d.fingerprint,
           do: S.abort(tx, :settlement_proof_mismatch)
  end

  defp settle_locked(tx, d, attempt_id, actor, p) do
    digest = MedEx.Serialization.digest(p)
    outcome = if p["outcome"] == "matched", do: "settled", else: "noncommitted"

    rows =
      S.rows(
        tx,
        "SELECT ordinal,token,stage,outcome,conditional_protected,evidence_ref,settlement_actor,settlement_proof_digest FROM delivery_attempts WHERE delivery_id=$1 AND attempt_id=$2 ORDER BY ordinal",
        [d.id, attempt_id]
      )

    case List.last(rows) do
      [_, token, "settlement", ^outcome, _, ref, ^actor, ^digest] ->
        if token == p["token"] and ref == p["audit_ref"],
          do: d.status,
          else: S.abort(tx, :settlement_conflict)

      [_, _, "settlement", _, _, _, _, _] ->
        S.abort(tx, :settlement_conflict)

      _ ->
        append_verified_settlement(tx, d, attempt_id, actor, p, digest, outcome, rows)
    end
  end

  defp append_verified_settlement(tx, d, attempt_id, actor, p, digest, outcome, rows) do
    token = p["token"]
    result = p["result_ordinal"]

    case rows do
      [
        [claim, ^token, "claim", "admitted", protected, nil, nil, nil],
        [send, ^token, "send", "possible_send", protected, nil, nil, nil],
        [^result, ^token, "result", prior, protected, _, nil, nil]
      ]
      when claim < send and send < result and prior in ["unknown", "conflict"] ->
        validate_settlement_history!(tx, d, attempt_id, p, outcome, prior, claim)

        [[_]] =
          S.rows(
            tx,
            "INSERT INTO delivery_attempts(delivery_id,attempt_id,token,stage,outcome,conditional_protected,evidence_ref,settlement_actor,settlement_proof_digest) VALUES($1,$2,$3,'settlement',$4,$5,$6,$7,$8) RETURNING ordinal",
            [d.id, attempt_id, token, outcome, protected, p["audit_ref"], actor, digest]
          )

        project_settlement(tx, d, attempt_id, p, outcome)

      _ ->
        S.abort(tx, :settlement_history_invalid)
    end
  end

  defp validate_settlement_history!(tx, d, attempt_id, p, outcome, prior, claim) do
    validate_settlement_state!(tx, d, p, outcome, prior)

    # Any subsequent possible effect is incompatible with this attempt's
    # proof. Claim-only noncommit rows are harmless, but live claims are not.
    unless S.rows(
             tx,
             "SELECT ordinal FROM delivery_attempts WHERE delivery_id=$1 AND attempt_id<>$2 AND ordinal>$3 AND stage='send' LIMIT 1",
             [d.id, attempt_id, claim]
           ) == [],
           do: S.abort(tx, :settlement_later_effect)

    unless is_nil(d.remote_ref) or (outcome == "settled" and d.remote_ref == p["remote_ref"]),
      do: S.abort(tx, :settlement_remote_conflict)
  end

  defp validate_settlement_state!(tx, d, p, outcome, prior) do
    unless d.status in ["unresolved", "conflict", "retryable"] and
             is_nil(d.token) and is_nil(d.lease_until) and
             history_ordinal(tx, d.id) == p["history_ordinal"],
           do: S.abort(tx, :stale_settlement)

    if outcome == "noncommitted" and (prior != "unknown" or d.status == "conflict"),
      do: S.abort(tx, :settlement_conflict)
  end

  defp project_settlement(tx, d, attempt, p, outcome) do
    history = attempts(tx, d.id)

    cond do
      outcome == "settled" and confirmation_allowed?(history, false) ->
        persist_outcome(
          tx,
          d,
          "confirmed",
          p["remote_ref"],
          %{
            "safe_confirmation" => true,
            "basis" => "verified_remote_audit",
            "attempt" => attempt
          },
          nil
        )

        "confirmed"

      outcome == "noncommitted" and dispatch_allowed?(history, false) ->
        S.rows(
          tx,
          "UPDATE outbox_deliveries SET status='retryable',executions=0,next_due_at=clock_timestamp(),last_error=NULL,claim_token=NULL,lease_until=NULL WHERE id=$1",
          [d.id]
        )

        "retryable"

      true ->
        S.rows(
          tx,
          "UPDATE outbox_deliveries SET status='unresolved',next_due_at=NULL,last_error='settlement_incomplete' WHERE id=$1",
          [d.id]
        )

        "unresolved"
    end
  end

  def authorize(db, id, enc, actor),
    do:
      locked(db, id, fn tx, d ->
        unless d.encounter == enc, do: S.abort(tx, :unauthorized)
        S.authorize_encounter!(tx, enc, actor, :clinician, :read)
        :ok
      end)

  defp persist_outcome(tx, d, status, remote, proof, code) do
    next =
      if status in ["retryable", "unresolved"] and d.executions < 5,
        do: Enum.at(@delays, d.executions),
        else: nil

    executions = if next, do: d.executions + 1, else: d.executions

    S.rows(
      tx,
      "UPDATE outbox_deliveries SET status=$2,remote_ref=COALESCE($3,remote_ref),proof=$4,last_error=$5,next_due_at=CASE WHEN $6::integer IS NULL THEN NULL ELSE clock_timestamp()+$6*interval '1 second' END,executions=$7,claim_token=NULL,lease_until=NULL WHERE id=$1",
      [d.id, status, remote, proof, code, next, executions]
    )
  end

  defp require_claim!(tx, d, c) do
    unless d.status == "dispatching" and d.token == c.token and d.attempt_id == c.attempt_id and
             S.rows(
               tx,
               "SELECT lease_until>clock_timestamp() FROM outbox_deliveries WHERE id=$1",
               [d.id]
             ) == [[true]],
           do: S.abort(tx, :stale_attempt)
  end

  defp append(tx, id, attempt, token, stage, outcome, protected, reference) do
    rows =
      S.rows(
        tx,
        "INSERT INTO delivery_attempts(delivery_id,attempt_id,token,stage,outcome,conditional_protected,evidence_ref) VALUES($1,$2,$3,$4,$5,$6,$7) ON CONFLICT(delivery_id,attempt_id,stage) DO NOTHING RETURNING ordinal",
        [id, attempt, token, stage, outcome, protected, reference]
      )

    case rows do
      [[ordinal]] when is_integer(ordinal) -> :ok
      _ -> S.abort(tx, :invalid_claim_history)
    end
  end

  defp attempts(tx, id),
    do:
      for(
        [attempt, outcome, protected] <-
          S.rows(
            tx,
            "SELECT DISTINCT ON(attempt_id) attempt_id,outcome,conditional_protected FROM delivery_attempts WHERE delivery_id=$1 ORDER BY attempt_id,ordinal DESC",
            [id]
          ),
        do: %{id: attempt, outcome: outcome, protected: protected}
      )

  defp locked(db, id, fun) do
    case S.rows(db, "SELECT encounter_id FROM outbox_deliveries WHERE id=$1", [id]) do
      [[enc]] ->
        S.encounter_scope(db, enc, fn tx -> locked_intent(tx, id, fun) end)

      _ ->
        {:error, :intent_missing}
    end
  end

  defp locked_intent(tx, id, fun) do
    case S.rows(
           tx,
           "SELECT " <> @fields <> " FROM outbox_deliveries WHERE id=$1 FOR UPDATE",
           [id]
         ) do
      [row] -> fun.(tx, Map.new(Enum.zip(@keys, row)))
      _ -> S.abort(tx, :intent_missing)
    end
  end

  defp safe_code(value) when is_atom(value), do: Atom.to_string(value)
  defp safe_code(_), do: "delivery_error"
end
