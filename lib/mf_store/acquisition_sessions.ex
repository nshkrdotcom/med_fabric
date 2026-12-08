defmodule MedFabric.Store.AcquisitionSessions do
  @moduledoc "Sole SQL owner for source-neutral admission, attempt reservations, durable facts and finalization. Every operation takes an explicit database or transaction."
  alias MedEx.{CanonicalJSON, Serialization}
  alias MedFabric.Store.AcquisitionSessions.{Attempts, Authority, Effects, Policy, Settlement}
  alias MedFabric.Store.Postgres

  @doc "Verify the actor has the requested encounter access inside the transaction."
  defdelegate authorize_encounter!(tx, id, actor, role, access, mode \\ :update), to: Authority
  @doc "Verify encounter access and a live browser session inside the transaction."
  defdelegate authorize_browser!(tx, id, enc, actor, role, access, mode \\ :update), to: Authority
  @doc "Run a transaction under current capture authority and the requested lock scope."
  defdelegate scoped(db, bind, fun, mode \\ :share), to: Authority
  @doc "Run a capture transaction with explicit transaction options."
  defdelegate scoped(db, bind, fun, mode, opts), to: Authority
  @doc "Check whether the capture binding still has current authority."
  defdelegate current?(db, bind), to: Authority
  @doc "Check whether the binding may still read acquisition status."
  defdelegate status_current?(db, bind), to: Authority
  @doc "Run a transaction under the binding's current status authority."
  defdelegate status_scoped(db, bind, fun), to: Authority

  @doc "Run a status transaction under the requested lock mode."
  defdelegate status_scoped(db, bind, fun, mode), to: Authority
  @doc "Run a status transaction with explicit transaction options."
  defdelegate status_scoped(db, bind, fun, mode, opts), to: Authority
  @doc "Read the acquisition and session snapshot under the requested lock mode."
  defdelegate snapshot!(tx, id, mode), to: Authority
  @doc "Verify that the locked source still has authority."
  defdelegate authorize_source!(tx, s, mode \\ :share), to: Authority
  @doc "Read remaining capture authority after the relevant rows are locked."
  defdelegate authority_ms(tx, id), to: Authority
  @doc "Renew the current acquisition connection within its authority limit."
  defdelegate heartbeat(db, bind, nonce, opts \\ []), to: Authority

  @doc "Compute one local open cutoff before source authority checkout."
  defdelegate open_deadline(db, bind, budget \\ 30_000), to: Effects
  @doc "Authorize an immutable operation before any physical submission."
  defdelegate authorize_effect(db, bind, fence, operation, prior, cutoff), to: Effects
  @doc "Authorize terminal work under settlement authority."
  defdelegate authorize_settlement(db, id, fence, operation, prior, cutoff), to: Effects
  @doc "Project conclusive physical evidence under the canonical SQL lock order."
  defdelegate project_effect(db, authorization, receipt, closed \\ nil), to: Effects

  @doc "Reserve the bound stream under its write scope."
  defdelegate reserve_stream(db, bind, stream, digest), to: Attempts
  @doc "Reserve or reuse an acquisition attempt inside a write transaction."
  defdelegate reserve_attempt(tx, s, stream), to: Attempts
  @doc "Reserve or reuse an attempt for terminal settlement."
  defdelegate reserve_settlement_attempt(tx, s, stream), to: Attempts
  @doc "Read and lock the attempt history for this acquisition and stream."
  defdelegate attempts(tx, id, stream), to: Attempts
  @doc "Record a durable receipt using the acquisition-before-attempt lock order."
  defdelegate record_receipt(tx, fence, receipt, closed \\ nil), to: Attempts
  @doc "Mark nonterminal attempt custody as quiescent or unknown."
  defdelegate mark_attempt(tx, fence, state), to: Attempts

  @doc "Close acquisition admission and request settlement."
  defdelegate stop(db, enc, id, actor), to: Settlement
  @doc "Read the terminal result for the matching final inventory."
  defdelegate completed(db, bind, final), to: Settlement
  @doc "Record the accepted final inventory for the current binding."
  defdelegate accept_final(db, bind, final, clock), to: Settlement
  @doc "Freeze the bounded finalization input inside the settlement transaction."
  defdelegate freeze(tx, s), to: Settlement
  @doc "Freeze the settlement input for the armed run with unknown-commit readback."
  defdelegate freeze_settlement(db, id, run_id, deadline), to: Settlement
  @doc "Arm the exact due settlement run before starting work."
  defdelegate begin_settlement_work(db, id, run_id), to: Settlement
  @doc "Read back the current exact work token under writable policy."
  defdelegate confirm_settlement_work(db, id, run_id), to: Settlement
  @doc "Assert that the locked acquisition still has the expected work token."
  defdelegate assert_run!(tx, id, run_id), to: Settlement
  @doc "Read the exact frozen input for this armed run before its deadline."
  defdelegate begin_verification(db, id, run_id, deadline), to: Settlement
  @doc "Complete a positively retired run under its exact work token."
  defdelegate finish_settlement_work(db, id, run_id, result), to: Settlement
  @doc "Reconcile a retired run after an earlier unconfirmed finish transaction."
  defdelegate reconcile_settlement_work(db, id, run_id, result), to: Settlement
  @doc "Check for armed runs that require cold reconciliation."
  defdelegate stranded_runs?(db), to: Settlement
  @doc "Normalize interrupted runs after cold physical reconciliation."
  defdelegate recover_interrupted_runs(db), to: Settlement
  @doc "Request verification again for the expected frozen digest."
  defdelegate retry_verification(db, enc, id, authority, expected_digest), to: Settlement
  @doc "Promote verified native evidence into the acquisition manifest."
  defdelegate promote(db, id, proof, deadline), to: Settlement
  @doc "Block acquisition progress pending reconciliation."
  defdelegate block_acquisition(db, id, reason), to: Settlement
  @doc "List acquisitions eligible for expiry processing."
  defdelegate expiring(db), to: Settlement
  @doc "Expire reservations that never acquired source authority."
  defdelegate expire_unadmitted(db), to: Settlement
  @doc "Close authority and claim an expired acquisition for settlement."
  defdelegate expire(db, id, clock), to: Settlement

  @profiles ["paired_exam", "plx_spot_check", "browser_microphone"]
  @snapshot_bytes 16_777_216
  @closure_bytes 65_536
  @fact_rows 16_384
  @closure_rows 16
  @manifest_db_bytes 134_217_728
  @list_manifest_budget 16_777_216
  def manifest_body_limit, do: @manifest_db_bytes
  def nonce, do: :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
  @doc false
  def rows(%Postgres{} = db, sql, args) do
    case Postgres.read(db, fn tx -> rows(tx, sql, args) end) do
      {:ok, rows} -> rows
      _ -> raise DBConnection.ConnectionError, message: "bounded database read unavailable"
    end
  end

  def rows(%DBConnection{} = tx, sql, args),
    do: Postgrex.query!(tx, sql, args, queue: false, timeout: 2_000).rows

  @doc false
  @spec abort(DBConnection.t(), term()) :: no_return()
  def abort(tx, reason), do: Postgrex.rollback(tx, {:domain_rejected, reason})

  @doc false
  def write(db, fun, opts \\ []) do
    case Postgres.write(db, fun, opts) do
      {:error, {:rejected, reason}} -> {:error, reason}
      outcome -> outcome
    end
  end

  def create_browser(db, enc, actor, session, page, request_id) do
    if Enum.all?([page, request_id], &identifier?/1) do
      encounter_scope(db, enc, &create_browser_locked(&1, enc, actor, session, page, request_id))
    else
      {:error, :invalid_creation}
    end
  end

  @doc "Current or last own browser acquisition; never returns page or binding credentials."
  def browser_status(db, enc, actor, session) do
    write(db, fn tx ->
      authorize_browser!(tx, session, enc, actor, :patient, :read, :share)

      case rows(
             tx,
             """
             SELECT a.id,a.state,a.disposition,m.digest,
                    COALESCE((SELECT jsonb_agg(jsonb_build_object(
                      'attempt', t.number, 'durable_sample', t.receipt->>'durable_sample',
                      'durable_sequence', t.receipt->>'durable_sequence') ORDER BY t.number)
                      FROM stream_attempts t WHERE t.acquisition_id=a.id AND t.receipt IS NOT NULL), '[]'::jsonb)
             FROM acquisitions a
             LEFT JOIN acquisition_manifests m ON m.acquisition_id=a.id
             WHERE a.encounter_id=$1 AND a.principal=$2 AND a.source_kind='browser'
             ORDER BY (a.state IN ('reserved','capturing','settlement_pending','finalizing','verification_blocked')) DESC,
                      a.created_at DESC,a.id DESC LIMIT 1
             """,
             [enc, actor]
           ) do
        [] ->
          %{acquisition: nil, active: false}

        [[id, state, disposition, digest, prefixes]] ->
          %{
            acquisition: id,
            state: state,
            disposition: disposition,
            active:
              state in [
                "reserved",
                "capturing",
                "settlement_pending",
                "finalizing",
                "verification_blocked"
              ],
            digest: digest,
            committed_prefixes: prefixes,
            unsent_tail:
              if(disposition in ["finished", "no_evidence"], do: "none", else: "unknown")
          }
      end
    end)
  end

  defp create_browser_locked(tx, enc, actor, session, page, request_id) do
    authorize_browser!(tx, session, enc, actor, :patient, :mutate)
    writable!(tx)

    case rows(
           tx,
           "SELECT page,session_id,acquisition_id,binding_secret FROM browser_creations WHERE encounter_id=$1 AND actor=$2 AND request_id=$3",
           [enc, actor, request_id]
         ) do
      [[^page, ^session, id, secret]] ->
        %{acquisition: id, creation: secret, page: page}

      [] ->
        id = nonce()
        secret = nonce()
        insert_acquisition!(tx, id, enc, "browser", actor, "browser_microphone", nil)

        rows(
          tx,
          "INSERT INTO browser_creations(encounter_id,actor,request_id,page,session_id,acquisition_id,binding_hash,binding_secret) VALUES($1,$2,$3,$4,$5,$6,$7,$8)",
          [enc, actor, request_id, page, session, id, Serialization.sha256(secret), secret]
        )

        %{acquisition: id, creation: secret, page: page}

      _ ->
        abort(tx, :creation_conflict)
    end
  end

  def admit(db, principal, hello) do
    case admit_result(db, principal, hello) do
      {:error, {:rejected, reason}} -> {:error, reason}
      {:error, {:not_submitted, :checkout_refused}} -> {:error, {:not_submitted, :unavailable}}
      outcome -> outcome
    end
  end

  @doc "Admission result preserving the originating transaction disposition for root custody."
  def admit_result(db, principal, hello) when is_map(principal) and is_map(hello) do
    with 3 <- hello["api_revision"],
         true <- Enum.all?(~w(acquisition encounter boot), &identifier?(hello[&1])),
         true <- hello["profile"] in @profiles,
         :ok <- descriptors(principal, hello) do
      Postgres.write(db, fn tx -> admit_locked(tx, principal, hello) end, admission: true)
    else
      _ -> {:error, {:rejected, :invalid_hello}}
    end
  end

  def admit_result(_, _, _), do: {:error, {:rejected, :invalid_hello}}

  defp admit_locked(tx, principal, hello) do
    enc = hello["encounter"]
    id = hello["acquisition"]
    profile = hello["profile"]
    actor = principal.id
    writable!(tx)
    site = admission_authority!(tx, principal, hello)

    admit_acquisition!(tx, principal, enc, id, profile, actor)

    existing =
      rows(
        tx,
        "SELECT boot,descriptors,generation,authority_state,maximum_at>clock_timestamp() FROM acquisition_sessions WHERE id=$1 FOR UPDATE",
        [id]
      )

    lease = nonce()

    phase = admission_phase(tx, id)

    if phase in ["reserved", "capturing"] do
      admit_session!(tx, existing, principal, hello, {id, enc, profile, actor}, site, lease)

      rows(
        tx,
        "UPDATE acquisition_sessions SET generation=generation+1,lease_hash=$2,connection_state='active',expires_at=LEAST(maximum_at,clock_timestamp()+interval '30 seconds') WHERE id=$1",
        [id, Serialization.sha256(lease)]
      )

      rows(tx, "UPDATE acquisitions SET state='capturing' WHERE id=$1 AND state='reserved'", [id])

      if existing == [],
        do:
          charge!(
            tx,
            id,
            Map.take(hello, ~w(acquisition encounter profile boot descriptors)),
            :identity
          )
    else
      # This rotates only the live disclosure binding. Frozen authority facts and
      # the capture expiry are unchanged; no source operation is reopened.
      verify_readmission_identity!(tx, existing, hello)

      rows(
        tx,
        "UPDATE acquisition_sessions SET generation=generation+1,lease_hash=$2,connection_state='active' WHERE id=$1",
        [id, Serialization.sha256(lease)]
      )
    end

    [[generation]] = rows(tx, "SELECT generation FROM acquisition_sessions WHERE id=$1", [id])

    remaining =
      if phase in ["reserved", "capturing"],
        do: authority_ms(tx, id),
        else: Authority.disclosure_ms(tx, id)

    unless remaining > 0, do: abort(tx, :authority_ended)

    %{
      id: id,
      encounter: enc,
      source_kind: principal.kind,
      principal: actor,
      browser_session: Map.get(principal, :session),
      profile: profile,
      boot: hello["boot"],
      generation: generation,
      lease: lease,
      connection: nonce(),
      authority_ms: remaining,
      phase: admission_phase(tx, id)
    }
  end

  defp verify_readmission_identity!(tx, existing, hello) do
    case existing do
      [[boot, descriptors, _, _, _]] ->
        unless boot == hello["boot"] and descriptors == hello["descriptors"],
          do: abort(tx, :immutable_source_changed)

      _ ->
        abort(tx, :session_missing)
    end
  end

  defp admit_acquisition!(tx, principal, enc, id, profile, actor) do
    case rows(
           tx,
           "SELECT encounter_id,source_kind,principal,profile,state FROM acquisitions WHERE id=$1 FOR UPDATE",
           [id]
         ) do
      [] when principal.kind == :device ->
        insert_acquisition!(tx, id, enc, "device", actor, profile, nil)

      [[^enc, kind, ^actor, ^profile, state]]
      when state in [
             "reserved",
             "capturing",
             "settlement_pending",
             "finalizing",
             "sealed",
             "verification_blocked",
             "integrity_blocked"
           ] ->
        unless kind == to_string(principal.kind), do: abort(tx, :principal_changed)

      _ ->
        abort(tx, :resume_conflict)
    end
  end

  defp admit_session!(tx, existing, principal, hello, {id, enc, profile, actor}, site, lease) do
    case existing do
      [] ->
        {device, patient, browser} =
          if principal.kind == :device,
            do: {actor, nil, nil},
            else: {nil, actor, principal.session}

        rows(
          tx,
          "INSERT INTO acquisition_sessions(id,encounter_id,source_kind,principal,profile,device_id,patient_actor,browser_session,boot,site,descriptors,lease_hash,expires_at,maximum_at) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,clock_timestamp()+interval '30 seconds',clock_timestamp()+interval '30 minutes')",
          [
            id,
            enc,
            to_string(principal.kind),
            actor,
            profile,
            device,
            patient,
            browser,
            hello["boot"],
            site,
            hello["descriptors"],
            Serialization.sha256(lease)
          ]
        )

      [[boot, desc, _, "authorized", true]] ->
        unless boot == hello["boot"] and desc == hello["descriptors"],
          do: abort(tx, :immutable_source_changed)

      _ ->
        abort(tx, :authority_ended)
    end
  end

  defp admission_phase(tx, id) do
    [[state]] = rows(tx, "SELECT state FROM acquisitions WHERE id=$1", [id])
    state
  end

  defp admission_authority!(tx, %{kind: :device, id: actor}, hello) do
    enc = hello["encounter"]

    case rows(tx, "SELECT closed_at FROM encounters WHERE id=$1 FOR UPDATE", [enc]) do
      [[nil]] -> :ok
      _ -> abort(tx, :encounter_closed)
    end

    case rows(
           tx,
           "SELECT g.site FROM device_grants g JOIN device_credentials c USING(device_id) WHERE g.encounter_id=$1 AND g.device_id=$2 AND g.profile=$3 AND NOT g.revoked AND NOT c.revoked AND g.expires_at>clock_timestamp() FOR SHARE OF g,c",
           [enc, actor, hello["profile"]]
         ) do
      [[site]] -> site
      _ -> abort(tx, :grant_denied)
    end
  end

  defp admission_authority!(tx, %{kind: :browser, id: actor, session: session}, hello) do
    authorize_browser!(tx, session, hello["encounter"], actor, :patient, :mutate)

    unless hello["profile"] == "browser_microphone" and is_binary(hello["creation"]),
      do: abort(tx, :invalid_creation)

    unless rows(
             tx,
             "SELECT acquisition_id FROM browser_creations WHERE acquisition_id=$1 AND actor=$2 AND session_id=$3 AND page=$4 AND binding_hash=$5",
             [
               hello["acquisition"],
               actor,
               session,
               hello["boot"],
               Serialization.sha256(hello["creation"])
             ]
           ) == [[hello["acquisition"]]], do: abort(tx, :invalid_creation)

    "browser microphone"
  end

  def settlement(db, id, fun, mode \\ :settlement) do
    write(
      db,
      fn tx ->
        snapshot = snapshot!(tx, id, mode)
        fun.(tx, snapshot)
      end
    )
  end

  def disconnected(db, bind) do
    settlement(db, bind.id, fn tx, s ->
      if s.generation == bind.generation and s.lease_hash == Serialization.sha256(bind.lease),
        do:
          rows(
            tx,
            "UPDATE acquisition_sessions SET connection_state='disconnected' WHERE id=$1",
            [s.id]
          )

      :ok
    end)
  end

  @doc "All evidence mutation serializes on the acquisition row before touching its family."
  def evidence_phase!(tx, id, kind) do
    state = rows(tx, "SELECT state FROM acquisitions WHERE id=$1 FOR UPDATE", [id])
    frozen = rows(tx, "SELECT frozen_at FROM acquisition_sessions WHERE id=$1 FOR SHARE", [id])

    allowed =
      case {state, frozen} do
        {[[phase]], [[at]]} -> Policy.evidence_writable?(phase, at, kind)
        _ -> false
      end

    unless allowed, do: abort(tx, :frozen_evidence)
    :ok
  end

  @doc "Charge canonical data, escaping, envelope/timestamp growth and independent row budgets before mutation."
  def charge!(tx, id, value, family, mode \\ :ordinary, previous \\ nil) do
    evidence_phase!(tx, id, mode)

    delta =
      byte_size(CanonicalJSON.encode(value)) -
        if(is_nil(previous), do: 0, else: byte_size(CanonicalJSON.encode(previous)))

    # Includes canonical keys, received timestamp, ordinal, row wrapper and worst escaping.
    charge = delta + if(is_nil(previous), do: 512, else: 0)
    {facts, events} = charged_rows(family, previous)
    limit = if mode == :settlement, do: @snapshot_bytes, else: @snapshot_bytes - @closure_bytes
    row_limit = if mode == :settlement, do: @fact_rows, else: @fact_rows - @closure_rows

    unless rows(
             tx,
             "UPDATE acquisitions SET evidence_bytes=evidence_bytes+$2,fact_count=fact_count+$3,event_count=event_count+$4 WHERE id=$1 AND evidence_bytes+$2<=$5 AND fact_count+$3<=$6 AND event_count+$4<=4096 RETURNING id",
             [id, charge, facts, events, limit, row_limit]
           ) == [[id]], do: abort(tx, :evidence_capacity)

    :ok
  end

  defp charged_rows(:event, nil), do: {0, 1}
  defp charged_rows(_family, nil), do: {1, 0}
  defp charged_rows(_family, _previous), do: {0, 0}

  def fact(tx, id, kind, body, mode \\ :ordinary) do
    charge!(tx, id, %{"type" => kind, "body" => body}, :fact, mode)

    rows(tx, "INSERT INTO acquisition_facts(acquisition_id,kind,fact) VALUES($1,$2,$3)", [
      id,
      kind,
      body
    ])

    :ok
  end

  def record_fact(db, bind, kind, body),
    do: scoped(db, bind, fn tx, s -> fact(tx, s.id, kind, body) end, :update)

  def facts(tx, id),
    do:
      for(
        [k, b, at] <-
          rows(
            tx,
            "SELECT kind,fact,recorded_at FROM acquisition_facts WHERE acquisition_id=$1 ORDER BY ordinal",
            [id]
          ),
        do: %{"type" => k, "body" => b, "received_at" => DateTime.to_iso8601(at)}
      )

  def manifest(db, enc, id, actor, digest, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    write(
      db,
      fn tx ->
        authorize_encounter!(tx, enc, actor, :clinician, :read, :read)

        case rows(
               tx,
               "SELECT body FROM acquisition_manifests WHERE encounter_id=$1 AND acquisition_id=$2 AND digest=$3 AND octet_length(body::text)<=$4",
               [enc, id, digest, max_bytes]
             ) do
          [[body]] -> body
          _ -> abort(tx, :unverified_manifest)
        end
      end
    )
  end

  def manifest(_, _, _, _, _, _), do: {:error, :unverified_manifest}

  def list(db, enc, actor, max_manifest_bytes \\ @list_manifest_budget)
      when is_integer(max_manifest_bytes) and max_manifest_bytes >= 0 do
    # The device page refresh is a read model. It only needs the encounter's
    # shared authorization lock, never the capture control permits, and projects
    # only displayed manifest fields under an aggregate transfer budget.
    sql = """
    WITH base AS (
      SELECT
        a.id, a.created_at, a.profile, a.principal, s.site, a.state,
        a.settlement_failure_class, a.blocked_reason,
        f.freeze_id, f.digest AS frozen_digest,
        m.digest, r.choice, s.descriptors, s.generation,
        CASE
          WHEN m.body IS NULL THEN NULL
          ELSE jsonb_build_object(
            'defects', COALESCE(m.body -> 'defects', '[]'::jsonb),
            'inventory', CASE WHEN a.profile = 'plx_spot_check' THEN COALESCE(m.body -> 'inventory', '[]'::jsonb) ELSE '[]'::jsonb END,
            'streams', COALESCE((
              SELECT jsonb_object_agg(
                st.key,
                CASE
                  WHEN st.value ? 'index' THEN jsonb_build_object(
                    'clock', jsonb_build_object('state', st.value -> 'clock' -> 'state'),
                    'index', jsonb_build_object(
                      'segments', COALESCE((
                        SELECT jsonb_agg(jsonb_build_object(
                          'first_sample', seg -> 'first_sample',
                          'end_sample', seg -> 'end_sample',
                          'sha256', seg -> 'sha256'
                        ))
                        FROM jsonb_array_elements(COALESCE(st.value -> 'index' -> 'segments', '[]'::jsonb)) AS seg
                      ), '[]'::jsonb),
                      'spans', COALESCE((
                        SELECT jsonb_agg(jsonb_build_object(
                          'code', sp -> 'code',
                          'first_sample', sp -> 'first_sample',
                          'end_sample', sp -> 'end_sample'
                        ))
                        FROM jsonb_array_elements(COALESCE(st.value -> 'index' -> 'spans', '[]'::jsonb)) AS sp
                      ), '[]'::jsonb)
                    )
                  )
                  ELSE st.value
                END
              )
              FROM jsonb_each(COALESCE(m.body -> 'streams', '{}'::jsonb)) AS st(key, value)
            ), '{}'::jsonb)
          )
        END AS projected_manifest
      FROM acquisitions a
      JOIN acquisition_sessions s USING(id)
      LEFT JOIN acquisition_frozen_inputs f ON f.acquisition_id = a.id
      LEFT JOIN acquisition_manifests m ON m.acquisition_id = a.id
      LEFT JOIN reviews r ON r.acquisition_id = a.id
      WHERE a.encounter_id = $1
      ORDER BY a.created_at DESC, a.id DESC
      LIMIT 32
    ),
    budgeted AS (
      SELECT
        *,
        SUM(COALESCE(octet_length(projected_manifest::text), 0))
          OVER (ORDER BY created_at DESC, id DESC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
          AS cumulative_bytes
      FROM base
    )
    SELECT
      id, profile, principal, site, state,
      settlement_failure_class, blocked_reason, freeze_id, frozen_digest,
      CASE WHEN cumulative_bytes <= $2 THEN projected_manifest ELSE NULL END AS manifest,
      digest, choice, descriptors, generation,
      COALESCE((
        SELECT jsonb_agg(jsonb_build_array(o.id, o.body->>'kind', d.status) ORDER BY o.id)
        FROM observations o
        JOIN reviews r ON r.id = o.decision_id
        LEFT JOIN outbox_deliveries d ON d.observation_id = o.id
        WHERE r.acquisition_id = budgeted.id
      ), '[]'::jsonb)
    FROM budgeted
    ORDER BY created_at DESC, id DESC
    """

    write(db, fn tx ->
      authorize_encounter!(tx, enc, actor, :clinician, :read, :share)

      for [
            id,
            profile,
            principal,
            site,
            state,
            failure_class,
            blocked_reason,
            freeze_id,
            frozen_digest,
            body,
            digest,
            choice,
            descriptors,
            generation,
            metrics
          ] <-
            rows(tx, sql, [enc, max_manifest_bytes]),
          do: %{
            id: id,
            profile: profile,
            device: principal,
            site: site,
            phase: state,
            failure_class: failure_class,
            blocked_reason: blocked_reason,
            freeze_id: freeze_id,
            frozen_digest: frozen_digest,
            manifest: body,
            digest: digest,
            choice: choice,
            descriptors: descriptors,
            generation: generation,
            metrics: metrics
          }
    end)
  end

  def recovery_ids(db, excluded \\ []) when is_list(excluded) and length(excluded) <= 64 do
    for [id] <-
          rows(
            db,
            "SELECT a.id FROM acquisitions a JOIN acquisition_sessions s USING(id) WHERE a.state IN ('settlement_pending','finalizing') AND settlement_run_id IS NULL AND settlement_next_due_at<=clock_timestamp() AND a.id<>ALL($1::text[]) ORDER BY settlement_next_due_at,a.id LIMIT 64",
            [excluded]
          ),
        do: id
  end

  def phase(db, id) do
    case rows(db, "SELECT state FROM acquisitions WHERE id=$1", [id]) do
      [[state]] -> {:ok, state}
      _ -> {:error, :unknown_acquisition}
    end
  end

  # Shared row locks protect this read-only capability snapshot. An optional
  # viewer does not reserve the acquisition permit used by capture control.
  def preview_authority(db, enc, id, actor, session),
    do:
      write(
        db,
        fn tx ->
          authorize_browser!(tx, session, enc, actor, :clinician, :mutate, :share)
          s = snapshot!(tx, id, :share)

          unless s.encounter == enc and s.state == "capturing" and s.authority == "authorized" and
                   is_map(s.descriptors["audio"]),
                 do: abort(tx, :preview_denied)

          authorize_source!(tx, s)

          [[viewer_remaining]] =
            rows(
              tx,
              "SELECT GREATEST(0,FLOOR(EXTRACT(EPOCH FROM (expires_at-clock_timestamp()))*1000))::integer FROM browser_sessions WHERE id=$1",
              [session]
            )

          remaining = min(25_000, min(authority_ms(tx, id), viewer_remaining))
          unless remaining > 0, do: abort(tx, :preview_denied)
          Map.put(s, :preview_remaining_ms, remaining)
        end
      )

  @doc "Encounter-first transaction; PostgreSQL is the sole lock authority."
  def encounter_scope(db, enc, fun, opts \\ []) do
    write(
      db,
      fn tx ->
        rows(tx, "SELECT id FROM encounters WHERE id=$1 FOR UPDATE", [enc])
        fun.(tx)
      end,
      opts
    )
  end

  def writable!(tx) do
    unless rows(
             tx,
             "SELECT recovery_state FROM deployment_identity WHERE singleton FOR SHARE",
             []
           ) == [
             ["current"]
           ],
           do: abort(tx, :restore_reconciliation_required)
  end

  def identifier?(s), do: is_binary(s) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,96}\z/, s)

  defp insert_acquisition!(tx, id, enc, kind, principal, profile, parent) do
    case rows(
           tx,
           "INSERT INTO acquisitions(id,encounter_id,source_kind,principal,profile,state,parent_acquisition_id,artifact_key) VALUES($1,$2,$3,$4,$5,'reserved',$6,$7) ON CONFLICT DO NOTHING RETURNING id",
           [id, enc, kind, principal, profile, parent, Serialization.sha256(id)]
         ) do
      [[^id]] -> :ok
      _ -> abort(tx, :active_profile_busy)
    end
  end

  defp descriptors(principal, hello) do
    expected =
      case hello["profile"] do
        "paired_exam" -> ["audio", "ecg"]
        "browser_microphone" -> ["audio"]
        "plx_spot_check" -> []
      end

    desc = hello["descriptors"]

    valid =
      is_map(desc) and Enum.sort(Map.keys(desc)) == expected and
        Enum.all?(desc, &valid_descriptor?(principal, hello, &1))

    if valid, do: :ok, else: {:error, :invalid_descriptors}
  end

  defp valid_descriptor?(principal, hello, {name, wire}) do
    case Serialization.stream_spec(wire) do
      {:ok, spec} ->
        descriptor_identity?(spec, principal.id, hello, name) and
          Serialization.to_map(spec) == wire and waveform_preflight?(spec) and
          modality_matches?(hello["profile"], name, spec)

      _ ->
        false
    end
  end

  defp descriptor_identity?(spec, principal, hello, name) do
    spec.stream_id == name and spec.acquisition_id == hello["acquisition"] and
      spec.source_ref == principal and spec.boot_id == hello["boot"] and
      spec.descriptor_ref == Serialization.descriptor_ref(spec)
  end

  def writer_limits(%{stream_id: name}) do
    %{
      pending_frames: 16,
      pending_bytes: 262_144,
      max_frame_payload_bytes: if(name == "audio", do: 1920, else: 50),
      frames: if(name == "audio", do: 90_000, else: 18_000),
      artifact_bytes: if(name == "audio", do: 172_800_000, else: 900_000),
      journal_bytes: 67_108_864,
      index_bytes: 16_777_216,
      duration_seconds: 1800
    }
  end

  defp waveform_preflight?(spec) do
    match?(
      {:ok, _},
      MedEx.RecordingPlan.preflight(
        stream: spec,
        fence: String.duplicate("a", 32),
        limits: writer_limits(spec)
      )
    )
  end

  defp modality_matches?("browser_microphone", _name, spec),
    do:
      spec.modality == "medex:browser_microphone" and spec.encoding == :s16le and
        spec.sample_rate == {48_000, 1} and length(spec.channels) == 1

  defp modality_matches?(_profile, name, spec),
    do: spec.modality == if(name == "audio", do: "medex:diagnostic_audio", else: "medex:ecg")
end
