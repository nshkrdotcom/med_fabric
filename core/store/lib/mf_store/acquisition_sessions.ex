defmodule MedFabric.Store.AcquisitionSessions do
  @moduledoc "Sole SQL owner for source-neutral admission, attempt reservations, durable facts and finalization. Every operation takes an explicit database or transaction."
  alias MedEx.{CanonicalJSON, Closed, ContractRules, Receipt, Serialization}
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Store.{DeviceCommands, MeasurementEvents, Postgres}

  @profiles ["paired_exam", "plx_spot_check", "browser_microphone"]
  @max_attempts 33
  @snapshot_bytes 16_777_216
  @closure_bytes 65_536
  @fact_rows 16_384
  @closure_rows 16
  @manifest_db_bytes 134_217_728
  @list_manifest_budget 16_777_216
  def manifest_body_limit, do: @manifest_db_bytes
  def nonce, do: :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
  @doc false
  def rows(tx, sql, args),
    do: Postgrex.query!(Postgres.pool(tx), sql, args, queue: false, timeout: 2_000).rows

  @doc false
  @spec abort(DBConnection.t(), term()) :: no_return()
  def abort(tx, reason), do: Postgrex.rollback(tx, reason)

  def authorize_encounter!(tx, id, actor, role, access, mode \\ :update) do
    case rows(
           tx,
           "SELECT patient_actor,clinician_actor,closed_at FROM encounters WHERE id=$1" <>
             encounter_lock_clause(mode),
           [id]
         ) do
      [[patient, clinician, closed]] ->
        expected = if role == :patient, do: patient, else: clinician

        unless actor == expected and (access == :read or is_nil(closed)),
          do: abort(tx, :unauthorized)

      _ ->
        abort(tx, :unauthorized)
    end

    :ok
  end

  defp encounter_lock_clause(:read), do: ""
  defp encounter_lock_clause(:share), do: " FOR SHARE"
  defp encounter_lock_clause(_), do: " FOR UPDATE"

  defp snapshot_locks(:update), do: {" FOR UPDATE", " FOR UPDATE", " FOR UPDATE"}
  defp snapshot_locks(:settlement), do: {"", " FOR UPDATE", " FOR UPDATE"}
  defp snapshot_locks(:read), do: {"", "", ""}
  defp snapshot_locks(_), do: {" FOR SHARE", " FOR SHARE", " FOR KEY SHARE"}

  def authorize_browser!(tx, id, enc, actor, role, access, mode \\ :update) do
    authorize_encounter!(tx, enc, actor, role, access, mode)

    unless rows(
             tx,
             "SELECT id FROM browser_sessions WHERE id=$1 AND encounter_id=$2 AND actor=$3 AND role=$4 AND NOT revoked AND expires_at>clock_timestamp() FOR SHARE",
             [id, enc, actor, to_string(role)]
           ) == [[id]], do: abort(tx, :session_expired)

    :ok
  end

  def create_browser(db, enc, actor, session, page, request_id) do
    if Enum.all?([page, request_id], &identifier?/1) do
      encounter_scope(db, enc, &create_browser_locked(&1, enc, actor, session, page, request_id))
    else
      {:error, :invalid_creation}
    end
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

  def admit(db, principal, hello) when is_map(principal) and is_map(hello) do
    with 3 <- hello["api_revision"],
         true <- Enum.all?(~w(acquisition encounter boot), &identifier?(hello[&1])),
         true <- hello["profile"] in @profiles,
         :ok <- descriptors(principal, hello) do
      Postgres.transaction(
        db,
        fn tx ->
          admit_locked(tx, principal, hello)
        end,
        acquisition_ids: [hello["acquisition"]]
      )
    else
      _ -> {:error, :invalid_hello}
    end
  end

  def admit(_, _, _), do: {:error, :invalid_hello}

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
      if phase in ["reserved", "capturing"], do: authority_ms(tx, id), else: disclosure_ms(tx, id)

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

  def scoped(db, bind, fun, mode \\ :share) do
    Postgres.transaction(
      db,
      fn tx ->
        writable!(tx)
        snapshot = snapshot!(tx, bind.id, mode)
        remaining = authorize_binding!(tx, bind, snapshot, mode)
        fun.(tx, Map.put(snapshot, :authority_ms, remaining))
      end,
      acquisition_ids: [bind.id]
    )
  end

  def settlement(db, id, fun, class \\ :ordinary, mode \\ :settlement) do
    Postgres.transaction(
      db,
      fn tx ->
        snapshot = snapshot!(tx, id, mode)
        fun.(tx, snapshot)
      end,
      acquisition_ids: [id],
      control_class: class
    )
  end

  @doc "One immutable effect authorization, anchored before checkout and all locked queries."
  def effect(db, bind, fun, admission_budget \\ 2_000) do
    started = System.monotonic_time(:millisecond)

    scoped(
      db,
      bind,
      fn tx, s ->
        evidence_phase!(tx, s.id, :ordinary)
        admit_by = min(started + s.authority_ms, started + admission_budget)
        if System.monotonic_time(:millisecond) >= admit_by, do: abort(tx, :admission_expired)
        fun.(tx, s, admit_by)
      end,
      :update
    )
  end

  def current?(db, bind), do: match?({:ok, true}, scoped(db, bind, fn _, _ -> true end))

  def status_current?(db, bind),
    do: match?({:ok, true}, status_scoped(db, bind, fn _, _ -> true end))

  def status_scoped(db, bind, fun), do: status_scoped(db, bind, fun, :share)

  defp status_scoped(db, bind, fun, mode) do
    Postgres.transaction(
      db,
      fn tx ->
        writable!(tx)
        s = snapshot!(tx, bind.id, mode)

        unless s.generation == bind.generation and
                 s.lease_hash == Serialization.sha256(bind.lease) and
                 s.principal == bind.principal and s.profile == bind.profile and
                 s.source_kind == to_string(bind.source_kind) and
                 (s.source_kind != "browser" or s.browser_session == bind.browser_session),
               do: abort(tx, :stale_binding)

        if s.state == "capturing" do
          authorize_source!(tx, s)
        else
          authorize_disclosure!(tx, s)
        end

        fun.(tx, s)
      end,
      acquisition_ids: [bind.id]
    )
  end

  defp authorize_disclosure!(tx, s) do
    unless is_nil(s.closed_at), do: abort(tx, :encounter_closed)

    case s.source_kind do
      "device" ->
        unless rows(
                 tx,
                 "SELECT c.device_id FROM device_credentials c JOIN device_grants g USING(device_id) WHERE c.device_id=$1 AND g.encounter_id=$2 AND g.profile=$3 AND NOT c.revoked AND NOT g.revoked FOR SHARE OF c,g",
                 [s.device, s.encounter, s.profile]
               ) == [[s.device]], do: abort(tx, :grant_denied)

      "browser" ->
        unless rows(
                 tx,
                 "SELECT id FROM browser_sessions WHERE id=$1 AND actor=$2 AND NOT revoked FOR SHARE",
                 [s.browser_session, s.principal]
               ) == [[s.browser_session]], do: abort(tx, :session_expired)
    end

    unless disclosure_ms(tx, s.id) > 0, do: abort(tx, :authority_ended)
    :ok
  end

  defp disclosure_ms(tx, id) do
    case rows(
           tx,
           "SELECT GREATEST(0,LEAST(30000,FLOOR(EXTRACT(EPOCH FROM (COALESCE(g.expires_at,b.expires_at)-clock_timestamp()))*1000)))::integer FROM acquisition_sessions s LEFT JOIN device_grants g ON g.encounter_id=s.encounter_id AND g.device_id=s.device_id AND g.profile=s.profile LEFT JOIN browser_sessions b ON b.id=s.browser_session WHERE s.id=$1",
           [id]
         ) do
      [[remaining]] when is_integer(remaining) -> remaining
      _ -> 0
    end
  end

  def snapshot!(tx, id, mode) do
    enc =
      case rows(tx, "SELECT encounter_id FROM acquisitions WHERE id=$1", [id]) do
        [[enc]] -> enc
        _ -> abort(tx, :unknown_acquisition)
      end

    {encounter_lock, lock, session_lock} = snapshot_locks(mode)

    [[patient, clinician, closed]] =
      rows(
        tx,
        "SELECT patient_actor,clinician_actor,closed_at FROM encounters WHERE id=$1" <>
          encounter_lock,
        [enc]
      )

    [[state, kind, principal, profile, parent]] =
      rows(
        tx,
        "SELECT state,source_kind,principal,profile,parent_acquisition_id FROM acquisitions WHERE id=$1" <>
          lock,
        [id]
      )

    case rows(
           tx,
           "SELECT boot,site,descriptors,generation,lease_hash,authority_state,connection_state,expires_at,maximum_at,device_id,patient_actor,browser_session,final_inventory,frozen_at,frozen_generation FROM acquisition_sessions WHERE id=$1" <>
             session_lock,
           [id]
         ) do
      [
        [
          boot,
          site,
          descriptors,
          generation,
          lease,
          authority,
          connection,
          expires,
          maximum,
          device,
          browser_actor,
          browser_session,
          final,
          frozen,
          frozen_generation
        ]
      ] ->
        %{
          id: id,
          encounter: enc,
          patient: patient,
          clinician: clinician,
          closed_at: closed,
          state: state,
          source_kind: kind,
          principal: principal,
          profile: profile,
          repeat_of: parent,
          boot: boot,
          site: site,
          descriptors: descriptors,
          generation: generation,
          lease_hash: lease,
          authority: authority,
          connection: connection,
          expires_at: expires,
          maximum_at: maximum,
          device: device,
          browser_actor: browser_actor,
          browser_session: browser_session,
          final_inventory: final,
          frozen_at: frozen,
          frozen_generation: frozen_generation
        }

      _ ->
        abort(tx, :session_missing)
    end
  end

  defp authorize_binding!(tx, bind, s, mode) do
    unless same_binding?(s, bind) and Serialization.sha256(bind.lease) == s.lease_hash,
      do: abort(tx, :stale_binding)

    authorize_source!(tx, s, mode)
  end

  defp same_binding?(s, bind) do
    s.closed_at == nil and s.authority == "authorized" and s.generation == bind.generation and
      s.principal == bind.principal and s.profile == bind.profile and
      s.source_kind == to_string(bind.source_kind) and
      (s.source_kind != "browser" or s.browser_session == bind.browser_session)
  end

  def authorize_source!(tx, s, mode \\ :share) do
    unless is_nil(s.closed_at) and s.authority == "authorized", do: abort(tx, :authority_ended)

    case s.source_kind do
      "device" ->
        unless rows(
                 tx,
                 "SELECT c.device_id FROM device_credentials c JOIN device_grants g USING(device_id) WHERE c.device_id=$1 AND g.encounter_id=$2 AND g.profile=$3 AND NOT c.revoked AND NOT g.revoked" <>
                   source_lock(:device, mode),
                 [s.device, s.encounter, s.profile]
               ) == [[s.device]], do: abort(tx, :grant_denied)

      "browser" ->
        unless rows(
                 tx,
                 "SELECT id FROM browser_sessions WHERE id=$1 AND encounter_id=$2 AND actor=$3 AND role='patient' AND NOT revoked" <>
                   source_lock(:browser, mode),
                 [s.browser_session, s.encounter, s.principal]
               ) == [[s.browser_session]], do: abort(tx, :session_expired)
    end

    remaining = authority_ms(tx, s.id)
    unless remaining > 0, do: abort(tx, :authority_ended)
    remaining
  end

  defp source_lock(_, :read), do: ""
  defp source_lock(:device, _), do: " FOR SHARE OF g,c"
  defp source_lock(:browser, _), do: " FOR SHARE"

  # Sample clock_timestamp only after every narrower source/grant/session row is locked.
  def authority_ms(tx, id) do
    case rows(
           tx,
           "SELECT GREATEST(0,LEAST(30000,FLOOR(EXTRACT(EPOCH FROM (LEAST(s.expires_at,s.maximum_at,COALESCE(g.expires_at,s.maximum_at),COALESCE(b.expires_at,s.maximum_at))-clock_timestamp()))*1000)))::integer FROM acquisition_sessions s LEFT JOIN device_grants g ON g.encounter_id=s.encounter_id AND g.device_id=s.device_id AND g.profile=s.profile LEFT JOIN browser_sessions b ON b.id=s.browser_session WHERE s.id=$1",
           [id]
         ) do
      [[remaining]] -> remaining
      _ -> 0
    end
  end

  def heartbeat(db, bind, nonce) do
    if identifier?(nonce) do
      scoped(db, bind, fn tx, s ->
        evidence_phase!(tx, s.id, :ordinary)

        [[_lease_remaining]] =
          rows(
            tx,
            "UPDATE acquisition_sessions SET expires_at=LEAST(maximum_at,clock_timestamp()+interval '30 seconds'),connection_state='active' WHERE id=$1 RETURNING GREATEST(0,LEAST(30000,FLOOR(EXTRACT(EPOCH FROM (expires_at-clock_timestamp()))*1000)))::integer",
            [s.id]
          )

        stop =
          rows(
            tx,
            "SELECT ordinal FROM acquisition_facts WHERE acquisition_id=$1 AND kind='operator_stop' LIMIT 1",
            [s.id]
          ) != []

        %{nonce: nonce, remaining_ms: authority_ms(tx, s.id), stop_requested: stop}
      end)
    else
      {:error, :invalid_nonce}
    end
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

  @doc "Reserve a stream under the write scope before locking its attempt history."
  def reserve_stream(db, bind, stream, digest) do
    status_scoped(
      db,
      bind,
      fn tx, snapshot ->
        with {:ok, spec} <- Serialization.stream_spec(snapshot.descriptors[stream]),
             true <- spec.descriptor_ref == digest do
          history = attempts(tx, bind.id, stream)
          terminal = Enum.find(history, &(&1.state in ["terminal_recorded", "terminal"]))
          attempt = terminal || reserve_attempt(tx, snapshot, stream)
          {attempt, spec, history}
        else
          _ -> abort(tx, :invalid_stream)
        end
      end,
      :update
    )
  end

  def reserve_attempt(tx, s, stream) do
    unless s.state == "capturing" and is_nil(s.frozen_at) and Map.has_key?(s.descriptors, stream),
      do: abort(tx, :inactive)

    attempts = attempts(tx, s.id, stream)
    if length(attempts) >= @max_attempts - 1, do: abort(tx, :closure_capacity_exhausted)

    if Enum.any?(attempts, &(&1.state in ["open", "unknown"])),
      do: abort(tx, :prior_effect_not_quiescent)

    case Enum.find(attempts, &(&1.generation == s.generation)) do
      nil ->
        insert_attempt!(tx, s, stream)

      %{state: state} = attempt when state in ["reserved", "terminal_recorded", "terminal"] ->
        attempt

      _ ->
        abort(tx, :readmission_required)
    end
  end

  defp insert_attempt!(tx, s, stream) do
    fence = nonce()
    number = if stream == "audio", do: 1, else: 2
    charge_attempt!(tx, s.id, :ordinary)

    rows(
      tx,
      "INSERT INTO stream_attempts(acquisition_id,stream,number,generation,fence) VALUES($1,$2,$3,$4,$5)",
      [s.id, stream, number, s.generation, fence]
    )

    %{
      fence: fence,
      number: number,
      generation: s.generation,
      receipt: nil,
      index: nil,
      digest: nil,
      state: "reserved",
      terminal_status: nil,
      terminal_reason: nil
    }
  end

  @doc "Reserve a fresh journal solely for terminal settlement after raw authority has ended. Frozen evidence identity does not change."
  def reserve_settlement_attempt(tx, s, stream) do
    unless s.frozen_at == nil and s.state == "settlement_pending" and
             Map.has_key?(s.descriptors, stream),
           do: abort(tx, :settlement_not_authorized)

    previous = attempts(tx, s.id, stream)

    if Enum.any?(previous, &(&1.state in ["open", "unknown"])),
      do: abort(tx, :prior_effect_not_quiescent)

    case previous do
      [
        %{
          generation: generation,
          state: "reserved",
          receipt: nil,
          index: nil,
          digest: nil,
          terminal_status: nil,
          terminal_reason: nil
        } = row
        | _
      ]
      when generation == s.generation ->
        {:reused, row}

      _ ->
        insert_settlement_attempt!(tx, s, stream, previous)
    end
  end

  defp insert_settlement_attempt!(tx, s, stream, previous) do
    if length(previous) >= @max_attempts, do: abort(tx, :closure_capacity_exhausted)

    generation =
      if Enum.any?(previous, &(&1.generation == s.generation)) do
        [[generation]] =
          rows(
            tx,
            "UPDATE acquisition_sessions SET generation=generation+1 WHERE id=$1 RETURNING generation",
            [s.id]
          )

        generation
      else
        s.generation
      end

    charge_attempt!(tx, s.id, :settlement)
    fence = nonce()
    number = if stream == "audio", do: 1, else: 2

    rows(
      tx,
      "INSERT INTO stream_attempts(acquisition_id,stream,number,generation,fence) VALUES($1,$2,$3,$4,$5)",
      [s.id, stream, number, generation, fence]
    )

    {:new,
     %{
       fence: fence,
       number: number,
       generation: generation,
       receipt: nil,
       index: nil,
       digest: nil,
       state: "reserved",
       terminal_status: nil,
       terminal_reason: nil
     }}
  end

  def attempts(tx, id, stream) do
    for [f, g, n, state, r, index, digest, status, reason] <-
          rows(
            tx,
            "SELECT fence,generation,number,attempt_state,receipt,sealed_index,index_digest,terminal_status,terminal_reason FROM stream_attempts WHERE acquisition_id=$1 AND stream=$2 ORDER BY generation DESC FOR UPDATE",
            [id, stream]
          ),
        do: %{
          fence: f,
          generation: g,
          number: n,
          state: state,
          receipt: r,
          index: index,
          digest: digest,
          terminal_status: status,
          terminal_reason: reason
        }
  end

  def record_receipt(tx, fence, %Receipt{} = receipt, closed \\ nil) do
    unless match?({:ok, _}, Receipt.parse(receipt)), do: abort(tx, :invalid_receipt)

    case rows(
           tx,
           "SELECT acquisition_id,receipt,attempt_state FROM stream_attempts WHERE fence=$1 FOR UPDATE",
           [fence]
         ) do
      [[id, known, state]] ->
        evidence_phase!(tx, id, :settlement)
        verify_known_receipt!(tx, known, receipt)

        store_receipt!(tx, fence, known, state, receipt, closed)
        receipt

      _ ->
        abort(tx, :unknown_attempt)
    end
  end

  defp store_receipt!(tx, fence, known, state, receipt, closed)
       when state in ["terminal_recorded", "terminal"] do
    unless known == Receipt.to_map(receipt), do: abort(tx, :terminal_receipt_immutable)
    verify_terminal_receipt!(tx, fence, closed)
  end

  defp store_receipt!(tx, fence, _known, _state, receipt, closed),
    do: persist_receipt!(tx, fence, receipt, closed)

  defp verify_terminal_receipt!(_tx, _fence, nil), do: :ok

  defp verify_terminal_receipt!(tx, fence, closed) do
    unless rows(
             tx,
             "SELECT terminal_status,terminal_reason FROM stream_attempts WHERE fence=$1",
             [fence]
           ) ==
             [[to_string(closed.status), closed.reason]],
           do: abort(tx, :terminal_conflict)
  end

  defp verify_known_receipt!(_tx, nil, _receipt), do: :ok

  defp verify_known_receipt!(tx, known, receipt) do
    with {:ok, old} <- Receipt.parse(known), :ok <- Receipt.observe(old, receipt) do
      :ok
    else
      _ -> abort(tx, :receipt_conflict)
    end
  end

  defp persist_receipt!(tx, fence, receipt, nil),
    do:
      rows(
        tx,
        "UPDATE stream_attempts SET receipt=$2,attempt_state='open' WHERE fence=$1 AND receipt IS DISTINCT FROM $2",
        [fence, Receipt.to_map(receipt)]
      )

  defp persist_receipt!(tx, fence, receipt, %Closed{
         receipt: receipt,
         status: status,
         reason: reason
       }),
       do:
         rows(
           tx,
           "UPDATE stream_attempts SET receipt=$2,attempt_state='terminal_recorded',terminal_status=$3,terminal_reason=$4 WHERE fence=$1",
           [fence, Receipt.to_map(receipt), to_string(status), reason]
         )

  def mark_attempt(tx, fence, state) when state in ["quiescent", "unknown"] do
    [[id]] = rows(tx, "SELECT acquisition_id FROM stream_attempts WHERE fence=$1", [fence])
    evidence_phase!(tx, id, :settlement)

    rows(
      tx,
      "UPDATE stream_attempts SET attempt_state=$2 WHERE fence=$1 AND attempt_state NOT IN ('terminal_recorded','terminal')",
      [fence, state]
    )
  end

  @doc "All evidence mutation serializes on the acquisition row before touching its family."
  def evidence_phase!(tx, id, kind) do
    case rows(tx, "SELECT state FROM acquisitions WHERE id=$1 FOR UPDATE", [id]) do
      [["capturing"]] ->
        :ok

      [["settlement_pending"]] when kind == :settlement ->
        :ok

      [["integrity_blocked"]] when kind == :settlement ->
        unless rows(tx, "SELECT frozen_at FROM acquisition_sessions WHERE id=$1", [id]) == [[nil]],
               do: abort(tx, :frozen_evidence)

        :ok

      _ ->
        abort(tx, :frozen_evidence)
    end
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

  defp charge_attempt!(tx, id, mode) do
    evidence_phase!(tx, id, mode)
    limit = if mode == :settlement, do: @snapshot_bytes, else: @snapshot_bytes - @closure_bytes
    # Maximum canonical nine-field receipt, fence/generation/state/disposition and
    # timestamp wrappers. This is reserved once, never per waveform frame.
    unless rows(
             tx,
             "UPDATE acquisitions SET evidence_bytes=evidence_bytes+2048 WHERE id=$1 AND evidence_bytes+2048<=$2 RETURNING id",
             [id, limit]
           ) == [[id]], do: abort(tx, :evidence_capacity)
  end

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

  def stop(db, enc, id, actor) do
    settlement(
      db,
      id,
      fn tx, s ->
        authorize_encounter!(tx, enc, actor, :clinician, :mutate)
        unless s.encounter == enc and s.state == "capturing", do: abort(tx, :inactive)
        fact(tx, id, "operator_stop", %{"actor" => actor})
        begin_settlement!(tx, s, expiry_inventory(tx, s, id), "interrupted")
      end,
      :urgent,
      :update
    )
  end

  def completed(db, bind, final) do
    status_scoped(db, bind, fn tx, s ->
      unless is_nil(s.final_inventory) or s.final_inventory == final,
        do: abort(tx, :finish_conflict)

      case rows(tx, "SELECT state,disposition,blocked_reason FROM acquisitions WHERE id=$1", [
             s.id
           ]) do
        [["sealed", disposition, _]] ->
          [[digest, _]] =
            rows(tx, "SELECT digest,body FROM acquisition_manifests WHERE acquisition_id=$1", [
              s.id
            ])

          %{phase: "sealed", digest: digest, disposition: disposition}

        [[phase, _, reason]] ->
          %{phase: phase, reason: reason}
      end
    end)
  end

  @doc "Persist a PLX declaration before upload; close admission only after exact inventory verification."
  def accept_final(db, bind, final, clock) do
    case scoped(db, bind, fn tx, s -> accept_inventory!(tx, s, final, clock) end, :update) do
      # Pending PLX is a committed declaration, not a rolled-back transaction.
      {:ok, :inventory_pending} -> {:error, :inventory_pending}
      result -> result
    end
  end

  defp accept_inventory!(tx, %{state: "capturing"} = session, final, clock) do
    unless is_nil(session.final_inventory) or session.final_inventory == final,
      do: abort(tx, :finish_conflict)

    case validate_inventory!(tx, session, final) do
      :pending ->
        persist_inventory!(tx, session, final, :ordinary)
        :inventory_pending

      :ok ->
        settle_inventory!(tx, session, final, clock)
    end
  end

  defp accept_inventory!(tx, session, final, _clock) do
    unless session.final_inventory == final, do: abort(tx, :finish_conflict)
    %{phase: session.state}
  end

  defp settle_inventory!(tx, session, final, clock) do
    fact(tx, session.id, "clock_freeze", clock, :settlement)

    interrupted =
      Enum.any?(session.descriptors, fn {name, _} ->
        match?([%{terminal_status: "interrupted"} | _], attempts(tx, session.id, name))
      end)

    begin_settlement!(tx, session, final, if(interrupted, do: "interrupted", else: "finished"))
  end

  defp persist_inventory!(_tx, %{final_inventory: prior}, final, _mode) when prior == final,
    do: :ok

  defp persist_inventory!(tx, s, final, mode) do
    charge!(tx, s.id, final, :inventory, mode, s.final_inventory)
    rows(tx, "UPDATE acquisition_sessions SET final_inventory=$2 WHERE id=$1", [s.id, final])
    :ok
  end

  defp begin_settlement!(tx, s, final, disposition) do
    # Authority loss or operator stop may settle only the actual durable prefix.
    # Retain the prior source declaration without treating it as acquired evidence.
    if s.final_inventory && s.final_inventory != final,
      do: fact(tx, s.id, "declared_inventory", s.final_inventory, :settlement)

    persist_inventory!(tx, s, final, :settlement)

    rows(tx, "UPDATE acquisitions SET state='settlement_pending',disposition=$2 WHERE id=$1", [
      s.id,
      disposition
    ])

    DeviceCommands.close_pending(tx, s.id)
    %{phase: "settlement_pending"}
  end

  defp validate_inventory!(tx, %{profile: "plx_spot_check"} = s, final) do
    count = plx_inventory_count!(tx, final)
    inventory = MeasurementEvents.inventory(tx, s.id)

    expected = %{
      "count" => to_string(length(inventory)),
      "digest" =>
        Serialization.digest(
          for row <- inventory, do: [row["event"]["event_id"], row["fingerprint"]]
        )
    }

    cond do
      final == expected and
          Enum.all?(Enum.with_index(inventory), fn {row, i} ->
            row["event"]["gateway_sequence"] == to_string(i)
          end) ->
        :ok

      count > length(inventory) and
          Enum.all?(inventory, &(String.to_integer(&1["event"]["gateway_sequence"]) < count)) ->
        :pending

      true ->
        abort(tx, :inventory_conflict)
    end
  end

  defp validate_inventory!(tx, s, final) do
    unless final == %{}, do: abort(tx, :invalid_inventory)

    Enum.each(s.descriptors, fn {name, _} ->
      case attempts(tx, s.id, name) do
        [%{state: state, terminal_status: status} | _]
        when state in ["terminal_recorded", "terminal"] and status in ["finished", "interrupted"] ->
          :ok

        _ ->
          abort(tx, :inventory_pending)
      end
    end)
  end

  defp plx_inventory_count!(tx, %{"count" => count, "digest" => digest} = final)
       when map_size(final) == 2 do
    with {:ok, n} when n <= 4096 <- Serialization.parse_uint64(count),
         true <- ContractRules.digest?(digest) do
      n
    else
      _ -> abort(tx, :invalid_inventory)
    end
  end

  defp plx_inventory_count!(tx, _), do: abort(tx, :invalid_inventory)

  @doc "Create the sole canonical immutable finalization input, atomically with finalizing."
  def freeze(tx, s) do
    unless s.state == "settlement_pending" and is_nil(s.frozen_at),
      do: abort(tx, :freeze_not_ready)

    unless rows(
             tx,
             "SELECT count(*) FROM stream_attempts WHERE acquisition_id=$1 AND attempt_state IN ('open','unknown')",
             [s.id]
           ) == [[0]], do: abort(tx, :prior_effect_not_quiescent)

    [[at]] = rows(tx, "SELECT clock_timestamp()", [])

    rows(
      tx,
      "UPDATE acquisition_sessions SET frozen_at=$2,frozen_generation=generation WHERE id=$1",
      [s.id, at]
    )

    s = %{s | frozen_at: at, frozen_generation: s.generation}

    streams = Map.new(Enum.sort(s.descriptors), &frozen_stream!(tx, s.id, &1))

    [[disposition]] = rows(tx, "SELECT disposition FROM acquisitions WHERE id=$1", [s.id])

    session =
      Map.take(s, [
        :id,
        :encounter,
        :source_kind,
        :principal,
        :profile,
        :site,
        :boot,
        :descriptors,
        :frozen_at,
        :frozen_generation,
        :final_inventory,
        :repeat_of,
        :authority,
        :generation,
        :expires_at,
        :maximum_at
      ])
      |> canonical()

    commands =
      for [request, result, state, fingerprint, reads, expires, updated] <-
            rows(
              tx,
              "SELECT request,result,state,fingerprint,readback_count,expires_at,updated_at FROM device_commands WHERE acquisition_id=$1 ORDER BY id",
              [s.id]
            ),
          do: %{
            "request" => request,
            "result" => result,
            "state" => state,
            "fingerprint" => fingerprint,
            "readback_count" => to_string(reads),
            "expires_at" => DateTime.to_iso8601(expires),
            "updated_at" => DateTime.to_iso8601(updated)
          }

    authority = frozen_authority(tx, s)

    value = %{
      "authority" => authority,
      "session" => session,
      "streams" => streams,
      "inventory" => MeasurementEvents.inventory(tx, s.id),
      "facts" => facts(tx, s.id),
      "commands" => commands,
      "disposition" => disposition
    }

    bytes = CanonicalJSON.encode(value)

    unless map_size(streams) <= 2 and byte_size(bytes) <= @snapshot_bytes and
             length(value["inventory"]) <= 4096 and
             length(value["facts"]) + length(commands) <= @fact_rows,
           do: abort(tx, :snapshot_capacity)

    freeze_id = nonce()
    digest = Serialization.sha256(bytes)

    rows(
      tx,
      "INSERT INTO acquisition_frozen_inputs(acquisition_id,freeze_id,digest,bytes) VALUES($1,$2,$3,$4)",
      [s.id, freeze_id, digest, bytes]
    )

    rows(
      tx,
      "UPDATE acquisitions SET state='finalizing' WHERE id=$1 AND state='settlement_pending'",
      [s.id]
    )

    %{freeze_id: freeze_id, digest: digest, value: value}
  end

  defp canonical(%DateTime{} = t), do: DateTime.to_iso8601(t)
  defp canonical(v) when is_integer(v), do: to_string(v)
  defp canonical(v) when is_list(v), do: Enum.map(v, &canonical/1)
  defp canonical(v) when is_map(v), do: Map.new(v, fn {k, x} -> {to_string(k), canonical(x)} end)
  defp canonical(v) when is_atom(v) and v not in [nil, true, false], do: to_string(v)
  defp canonical(v), do: v

  def begin_verification(db, id, deadline) do
    settlement(db, id, fn tx, s ->
      unless s.state == "finalizing", do: abort(tx, :verification_not_pending)
      verification_deadline!(tx, deadline)

      case rows(
             tx,
             "UPDATE acquisitions SET verification_attempts=verification_attempts+1 WHERE id=$1 AND verification_attempts<2 RETURNING verification_attempts",
             [id]
           ) do
        [[attempt]] ->
          [[freeze_id, digest, bytes]] =
            rows(
              tx,
              "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
              [id]
            )

          {:raw, freeze_id, digest, bytes, attempt}

        _ ->
          rows(
            tx,
            "UPDATE acquisitions SET state='verification_blocked',blocked_reason='verification_retry_exhausted' WHERE id=$1",
            [id]
          )

          :blocked
      end
    end)
    |> decode_frozen_result()
  end

  defp decode_frozen_result({:ok, {:raw, freeze_id, digest, bytes, attempt}}),
    do: decode_frozen_input(freeze_id, digest, bytes, attempt)

  defp decode_frozen_result(other), do: other

  defp frozen_stream!(tx, id, {name, descriptor}) do
    history = attempts(tx, id, name)
    if length(history) > @max_attempts, do: abort(tx, :snapshot_capacity)
    latest = Enum.find(history, &(!is_nil(&1.receipt)))

    unless is_nil(latest) or latest.state == "terminal_recorded" or
             (latest.state == "quiescent" and latest.receipt["durable_sequence"] == "0" and
                latest.receipt["durable_sample"] == "0"),
           do: abort(tx, :unclosed_prefix)

    if latest && latest.terminal_status == "failed", do: abort(tx, :failed_terminal)

    {name,
     %{
       "descriptor" => descriptor,
       "attempts" => Enum.map(history, &(Map.drop(&1, [:index, :digest]) |> canonical()))
     }}
  end

  defp frozen_authority(tx, %{source_kind: "device"} = s) do
    [[revoked, credential_revoked, expires, actor]] =
      rows(
        tx,
        "SELECT g.revoked,c.revoked,g.expires_at,g.authorized_by FROM device_grants g JOIN device_credentials c USING(device_id) WHERE g.encounter_id=$1 AND g.device_id=$2 AND g.profile=$3",
        [s.encounter, s.device, s.profile]
      )

    %{
      "grant_revoked" => revoked,
      "credential_revoked" => credential_revoked,
      "grant_expires_at" => DateTime.to_iso8601(expires),
      "authorized_by" => actor
    }
  end

  defp frozen_authority(tx, s) do
    [[revoked, expires]] =
      rows(tx, "SELECT revoked,expires_at FROM browser_sessions WHERE id=$1", [
        s.browser_session
      ])

    %{"browser_revoked" => revoked, "browser_expires_at" => DateTime.to_iso8601(expires)}
  end

  defp decode_frozen_input(freeze_id, digest, bytes, attempt) do
    with {:ok, value} <- CanonicalJSON.decode(bytes),
         true <- Serialization.sha256(bytes) == digest do
      {:ok, %{freeze_id: freeze_id, digest: digest, value: value, attempt: attempt}}
    else
      _ -> {:error, :frozen_input_corrupt}
    end
  end

  @doc "Resource refusal consumes the same two-attempt budget as actual verification."
  @spec verification_resource_refused(term(), binary(), term()) :: {:ok, :ok} | {:error, term()}
  def verification_resource_refused(db, id, reason) do
    settlement(db, id, fn tx, s ->
      if s.state in ["settlement_pending", "finalizing"] do
        {code, phase} = resource_refusal(s.frozen_at, reason)

        rows(
          tx,
          "UPDATE acquisitions SET verification_attempts=LEAST(2,verification_attempts+1),state=CASE WHEN verification_attempts>=1 THEN $3 ELSE state END,blocked_reason=$2 WHERE id=$1",
          [id, code, phase]
        )
      end

      :ok
    end)
  end

  defp resource_refusal(nil, _reason), do: {"settlement_resource_capacity", "integrity_blocked"}
  defp resource_refusal(_frozen_at, reason), do: {bounded_reason(reason), "verification_blocked"}

  def verification_failed(db, id, reason, transient?) do
    settlement(db, id, fn tx, s ->
      if s.state == "settlement_pending",
        do:
          rows(
            tx,
            "UPDATE acquisitions SET state='integrity_blocked',blocked_reason=$2 WHERE id=$1",
            [id, bounded_reason(reason)]
          )

      if s.state == "finalizing" do
        rows(
          tx,
          "UPDATE acquisitions SET state=CASE WHEN $3 AND verification_attempts<2 THEN 'finalizing' WHEN $3 THEN 'verification_blocked' ELSE 'integrity_blocked' END,blocked_reason=$2 WHERE id=$1",
          [id, bounded_reason(reason), transient?]
        )
      end

      :ok
    end)
  end

  def verification_uncertain(db, id, reason) do
    settlement(db, id, fn tx, s ->
      phase = if is_nil(s.frozen_at), do: "integrity_blocked", else: "verification_blocked"

      unless s.state == "sealed",
        do:
          rows(tx, "UPDATE acquisitions SET state=$2,blocked_reason=$3 WHERE id=$1", [
            id,
            phase,
            bounded_reason(reason)
          ])

      :ok
    end)
  end

  @doc "Authorize another bounded verification of the same immutable frozen digest."
  @spec retry_verification(term(), binary(), binary(), binary(), binary()) ::
          {:ok, :ok} | {:error, term()}
  def retry_verification(db, enc, id, actor, expected_digest) do
    settlement(
      db,
      id,
      fn tx, s ->
        authorize_encounter!(tx, enc, actor, :clinician, :mutate)

        unless s.encounter == enc and s.state == "verification_blocked" and
                 not is_nil(s.frozen_at) and
                 is_binary(expected_digest) and
                 rows(
                   tx,
                   "SELECT digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
                   [
                     id
                   ]
                 ) == [[expected_digest]],
               do: abort(tx, :retry_denied)

        rows(
          tx,
          "UPDATE acquisitions SET state='finalizing',verification_attempts=0,blocked_reason=NULL WHERE id=$1",
          [id]
        )

        :ok
      end,
      :ordinary,
      :update
    )
  end

  @doc "The single compare-and-promote transaction. All bytes have been independently verified before entry."
  def promote(db, id, proof, deadline) do
    # These immutable terms need no database lock. Keep their potentially
    # large canonical encodings outside the bounded control transaction.
    with :ok <- validate_promotion_digests(proof) do
      settlement(db, id, fn tx, s ->
        promote_locked(tx, s, id, proof, deadline)
      end)
    end
  end

  defp validate_promotion_digests(proof) do
    cond do
      Serialization.digest(proof.manifest) != proof.digest ->
        {:error, :promotion_conflict}

      Enum.any?(proof.outputs, fn {_, out} -> Serialization.digest(out.index) != out.digest end) ->
        {:error, :terminal_conflict}

      true ->
        :ok
    end
  end

  defp promote_locked(tx, session, id, proof, deadline) do
    writable!(tx)

    unless RootAuthority.check(proof.root_owner, proof.root, %{
             root: proof.root,
             token: proof.root_token
           }) == :ok,
           do: abort(tx, :root_ownership_lost)

    unless rows(
             tx,
             "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
             [id]
           ) == [[proof.freeze_id, proof.frozen_digest]], do: abort(tx, :snapshot_changed)

    case rows(tx, "SELECT digest FROM acquisition_manifests WHERE acquisition_id=$1", [id]) do
      [[digest]] ->
        if digest == proof.digest and session.state == "sealed",
          do: digest,
          else: abort(tx, :manifest_conflict)

      [] ->
        verification_deadline!(tx, deadline)
        promote_manifest!(tx, session, id, proof, deadline)
    end
  end

  defp promote_manifest!(tx, s, id, proof, deadline) do
    unless s.state == "finalizing" and proof.manifest["acquisition"] == id and
             proof.manifest["freeze_id"] == proof.freeze_id and
             proof.manifest["frozen_digest"] == proof.frozen_digest,
           do: abort(tx, :promotion_conflict)

    expected = expected_terminal_set(tx, s)
    verify_terminal_set!(tx, proof, expected)
    Enum.each(expected, &verify_absence!(tx, proof.manifest, &1))
    verification_deadline!(tx, deadline)
    Enum.each(proof.outputs, &promote_output!(tx, proof.manifest, &1))

    rows(
      tx,
      "INSERT INTO acquisition_manifests(acquisition_id,encounter_id,digest,body,freeze_id,frozen_digest) VALUES($1,$2,$3,$4,$5,$6)",
      [id, s.encounter, proof.digest, proof.manifest, proof.freeze_id, proof.frozen_digest]
    )

    rows(
      tx,
      "UPDATE acquisitions SET state='sealed',blocked_reason=NULL WHERE id=$1 AND state='finalizing'",
      [id]
    )

    proof.digest
  end

  defp verification_deadline!(tx, deadline) do
    unless is_integer(deadline) and System.monotonic_time(:millisecond) < deadline,
      do: abort(tx, :verification_deadline)
  end

  defp expected_terminal_set(tx, session) do
    Map.new(session.descriptors, fn {name, _} ->
      latest = Enum.find(attempts(tx, session.id, name), &(!is_nil(&1.receipt)))
      {name, terminal_identity(latest)}
    end)
  end

  defp terminal_identity(nil), do: :absent

  defp terminal_identity(attempt),
    do:
      {attempt.fence, attempt.receipt, attempt.state, attempt.terminal_status,
       attempt.terminal_reason}

  defp verify_terminal_set!(tx, proof, expected) do
    unless expected == proof.expected_receipts and
             Enum.sort(Map.keys(proof.manifest["streams"])) == Enum.sort(Map.keys(expected)),
           do: abort(tx, :terminal_set_changed)

    required = for {name, {_, _, "terminal_recorded", _, _}} <- expected, do: name

    unless Enum.sort(Map.keys(proof.outputs)) == Enum.sort(required),
      do: abort(tx, :terminal_set_changed)
  end

  defp verify_absence!(tx, manifest, {name, :absent}) do
    unless manifest["streams"][name] == %{"state" => "no_evidence"} and
             manifest["disposition"] == "interrupted",
           do: abort(tx, :absence_conflict)
  end

  defp verify_absence!(tx, manifest, {name, {_, receipt, "quiescent", _, _}}) do
    unless receipt["durable_sequence"] == "0" and receipt["durable_sample"] == "0",
      do: abort(tx, :absence_conflict)

    verify_absence!(tx, manifest, {name, :absent})
  end

  defp verify_absence!(_, _, _), do: :ok

  defp promote_output!(tx, manifest, {name, out}) do
    unless manifest["streams"][name]["digest"] == out.digest and
             manifest["streams"][name]["index"] == out.index,
           do: abort(tx, :index_binding_changed)

    case rows(
           tx,
           "SELECT receipt,attempt_state,terminal_status,terminal_reason FROM stream_attempts WHERE fence=$1 FOR UPDATE",
           [out.fence]
         ) do
      [[receipt, "terminal_recorded", status, reason]] when receipt == out.receipt ->
        promote_terminal!(tx, out, status, reason)

      _ ->
        abort(tx, :terminal_conflict)
    end
  end

  defp promote_terminal!(tx, out, status, reason) do
    unless out.index["terminal"] == status and out.index["terminal_reason"] == reason,
      do: abort(tx, :terminal_conflict)

    rows(
      tx,
      "UPDATE stream_attempts SET attempt_state='terminal',sealed_index=$2,index_digest=$3 WHERE fence=$1",
      [out.fence, out.index, out.digest]
    )
  end

  def block_acquisition(db, id, reason) do
    settlement(db, id, fn tx, s ->
      unless s.state == "sealed",
        do:
          rows(
            tx,
            "UPDATE acquisitions SET state='integrity_blocked',blocked_reason=$2 WHERE id=$1",
            [id, bounded_reason(reason)]
          )

      :ok
    end)
  end

  defp bounded_reason(reason),
    do: reason |> inspect(limit: 8, printable_limit: 180) |> String.slice(0, 256)

  def manifest(db, enc, id, actor, digest, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    Postgres.transaction(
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
      end,
      acquisition_ids: [id]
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

    Postgres.transaction(db, fn tx ->
      authorize_encounter!(tx, enc, actor, :clinician, :read, :share)

      for [
            id,
            profile,
            principal,
            site,
            state,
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
            manifest: body,
            digest: digest,
            choice: choice,
            descriptors: descriptors,
            generation: generation,
            metrics: metrics
          }
    end)
  end

  def expiring(db),
    do:
      for(
        [id] <-
          rows(
            db,
            "SELECT s.id FROM acquisition_sessions s JOIN acquisitions a USING(id) JOIN encounters e ON e.id=s.encounter_id WHERE a.state IN ('capturing','settlement_pending') AND (s.authority_state<>'authorized' OR s.expires_at<=clock_timestamp() OR s.maximum_at<=clock_timestamp() OR e.closed_at IS NOT NULL OR (s.device_id IS NOT NULL AND EXISTS(SELECT 1 FROM device_credentials c JOIN device_grants g USING(device_id) WHERE c.device_id=s.device_id AND g.encounter_id=s.encounter_id AND g.profile=s.profile AND (c.revoked OR g.revoked OR g.expires_at<=clock_timestamp()))) OR (s.browser_session IS NOT NULL AND EXISTS(SELECT 1 FROM browser_sessions b WHERE b.id=s.browser_session AND (b.revoked OR b.expires_at<=clock_timestamp())))) LIMIT 64",
            []
          ),
        do: id
      )

  def expire_unadmitted(db) do
    ids =
      rows(
        db,
        "SELECT a.id,a.encounter_id FROM acquisitions a JOIN encounters e ON e.id=a.encounter_id WHERE a.state='reserved' AND NOT EXISTS(SELECT 1 FROM acquisition_sessions s WHERE s.id=a.id) AND (a.created_at<clock_timestamp()-interval '30 seconds' OR e.closed_at IS NOT NULL) ORDER BY a.encounter_id,a.id LIMIT 64",
        []
      )

    Enum.each(ids, fn [id, enc] ->
      Postgres.transaction(
        db,
        fn tx ->
          rows(tx, "SELECT id FROM encounters WHERE id=$1 FOR UPDATE", [enc])

          rows(
            tx,
            "UPDATE acquisitions SET state='integrity_blocked',blocked_reason='unadmitted_expiry',disposition='no_evidence' WHERE id=$1 AND state='reserved' AND NOT EXISTS(SELECT 1 FROM acquisition_sessions WHERE id=$1)",
            [id]
          )
        end,
        acquisition_ids: [id],
        control_class: :urgent
      )
    end)

    :ok
  end

  def expire(db, id) do
    settlement(
      db,
      id,
      fn tx, s ->
        if id in expiring(tx) do
          rows(
            tx,
            "UPDATE acquisition_sessions SET authority_state='expired',generation=generation+1,connection_state='disconnected' WHERE id=$1 AND authority_state='authorized'",
            [id]
          )

          {:expire, Map.keys(s.descriptors)}
        else
          :current
        end
      end,
      :urgent
    )
  end

  def finish_expiry(db, id, clock) do
    settlement(
      db,
      id,
      fn tx, s ->
        unless s.authority != "authorized" or s.state == "settlement_pending",
          do: abort(tx, :still_authorized)

        if s.state == "capturing" do
          fact(tx, id, "clock_freeze", clock, :settlement)

          fact(
            tx,
            id,
            "interrupted",
            %{"reason" => "authority_ended", "trailing_loss" => "unknown"},
            :settlement
          )

          final = expiry_inventory(tx, s, id)
          begin_settlement!(tx, s, final, "interrupted")
        else
          %{phase: s.state}
        end
      end,
      :urgent
    )
  end

  defp expiry_inventory(tx, s, id) do
    if s.profile == "plx_spot_check" do
      inventory = MeasurementEvents.inventory(tx, id)

      %{
        "count" => to_string(length(inventory)),
        "digest" =>
          Serialization.digest(
            for row <- inventory, do: [row["event"]["event_id"], row["fingerprint"]]
          )
      }
    else
      %{}
    end
  end

  def settlement_pending(db, id) do
    settlement(
      db,
      id,
      fn tx, s ->
        if s.state == "capturing",
          do: begin_settlement!(tx, s, expiry_inventory(tx, s, id), "interrupted")

        :ok
      end,
      :urgent
    )
  end

  def recovery_ids(db) do
    for [id] <-
          rows(
            db,
            "SELECT a.id FROM acquisitions a JOIN acquisition_sessions s USING(id) WHERE a.state IN ('settlement_pending','finalizing') ORDER BY a.created_at LIMIT 64",
            []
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
      Postgres.transaction(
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

  @doc "Reserve the exact bounded acquisition set before an encounter-locking control checkout."
  def encounter_scope(db, enc, fun, opts \\ []) do
    with {:ok, ids} <- control_ids(db, enc) do
      Postgres.transaction(
        db,
        fn tx ->
          rows(tx, "SELECT id FROM encounters WHERE id=$1 FOR UPDATE", [enc])
          exact_control_ids!(tx, enc, ids)
          fun.(tx)
        end,
        Keyword.put(opts, :acquisition_ids, ids)
      )
    end
  end

  def control_ids(db, enc) do
    ids =
      for [id] <-
            rows(db, "SELECT id FROM acquisitions WHERE encounter_id=$1 ORDER BY id LIMIT 65", [
              enc
            ]),
          do: id

    if length(ids) > 64, do: {:error, :control_capacity}, else: {:ok, ids}
  end

  def exact_control_ids!(tx, enc, ids) do
    case control_ids(tx, enc) do
      {:ok, ^ids} -> :ok
      _ -> abort(tx, :control_set_changed)
    end
  end

  def writable!(tx) do
    unless rows(tx, "SELECT recovery_state FROM deployment_identity WHERE singleton", []) == [
             ["current"]
           ],
           do: abort(tx, :restore_reconciliation_required)
  end

  def identifier?(s), do: is_binary(s) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,96}\z/, s)

  defp insert_acquisition!(tx, id, enc, kind, principal, profile, parent) do
    case rows(
           tx,
           "INSERT INTO acquisitions(id,encounter_id,source_kind,principal,profile,state,parent_acquisition_id) VALUES($1,$2,$3,$4,$5,'reserved',$6) ON CONFLICT DO NOTHING RETURNING id",
           [id, enc, kind, principal, profile, parent]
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
