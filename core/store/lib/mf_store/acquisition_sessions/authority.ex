defmodule MedFabric.Store.AcquisitionSessions.Authority do
  @moduledoc false
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedEx.Serialization
  alias MedFabric.Store.Postgres
  alias MedFabric.Store.AcquisitionSessions.Policy

  def authorize_encounter!(tx, id, actor, role, access, mode \\ :update) do
    case S.rows(
           tx,
           "SELECT patient_actor,clinician_actor,closed_at FROM encounters WHERE id=$1" <>
             encounter_lock_clause(mode),
           [id]
         ) do
      [[patient, clinician, closed]] ->
        expected = if role == :patient, do: patient, else: clinician

        unless actor == expected and (access == :read or is_nil(closed)),
          do: S.abort(tx, :unauthorized)

      _ ->
        S.abort(tx, :unauthorized)
    end

    :ok
  end

  defp encounter_lock_clause(:read), do: ""
  defp encounter_lock_clause(:share), do: " FOR SHARE"
  defp encounter_lock_clause(_), do: " FOR UPDATE"

  defp snapshot_locks(:update), do: {" FOR SHARE", " FOR UPDATE", " FOR UPDATE"}
  defp snapshot_locks(:settlement), do: {"", " FOR UPDATE", " FOR SHARE"}
  defp snapshot_locks(:heartbeat), do: {" FOR SHARE", " FOR SHARE", " FOR NO KEY UPDATE"}
  defp snapshot_locks(:read), do: {"", "", ""}
  defp snapshot_locks(_), do: {" FOR SHARE", " FOR SHARE", " FOR SHARE"}

  def authorize_browser!(tx, id, enc, actor, role, access, mode \\ :update) do
    authorize_encounter!(tx, enc, actor, role, access, mode)

    unless S.rows(
             tx,
             "SELECT id FROM browser_sessions WHERE id=$1 AND encounter_id=$2 AND actor=$3 " <>
               "AND " <>
               "role=$4 AND NOT revoked AND expires_at>clock_timestamp() FOR SHARE",
             [id, enc, actor, to_string(role)]
           ) == [[id]], do: S.abort(tx, :session_expired)

    :ok
  end

  def scoped(db, bind, fun, mode \\ :share) do
    Postgres.transaction(
      db,
      fn tx ->
        S.writable!(tx)
        snapshot = snapshot!(tx, bind.id, mode)
        remaining = authorize_binding!(tx, bind, snapshot, mode)
        fun.(tx, Map.put(snapshot, :authority_ms, remaining))
      end,
      acquisition_ids: [bind.id]
    )
  end

  def current?(db, bind), do: match?({:ok, true}, scoped(db, bind, fn _, _ -> true end))

  def status_current?(db, bind),
    do: match?({:ok, true}, status_scoped(db, bind, fn _, _ -> true end))

  def status_scoped(db, bind, fun), do: status_scoped(db, bind, fun, :share)

  def status_scoped(db, bind, fun, mode) do
    Postgres.transaction(
      db,
      fn tx ->
        S.writable!(tx)
        s = snapshot!(tx, bind.id, mode)

        unless s.generation == bind.generation and
                 s.lease_hash == Serialization.sha256(bind.lease) and
                 s.principal == bind.principal and s.profile == bind.profile and
                 s.source_kind == to_string(bind.source_kind) and
                 (s.source_kind != "browser" or s.browser_session == bind.browser_session),
               do: S.abort(tx, :stale_binding)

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
    unless is_nil(s.closed_at), do: S.abort(tx, :encounter_closed)

    case s.source_kind do
      "device" ->
        unless S.rows(
                 tx,
                 "SELECT c.device_id FROM device_credentials c JOIN device_grants g " <>
                   "USING(device_id) WHERE c.device_id=$1 AND g.encounter_id=$2 AND " <>
                   "g.profile=$3 AND NOT c.revoked AND NOT g.revoked FOR SHARE OF c,g",
                 [s.device, s.encounter, s.profile]
               ) == [[s.device]], do: S.abort(tx, :grant_denied)

      "browser" ->
        unless S.rows(
                 tx,
                 "SELECT id FROM browser_sessions WHERE id=$1 AND actor=$2 AND NOT revoked " <>
                   "FOR " <>
                   "SHARE",
                 [s.browser_session, s.principal]
               ) == [[s.browser_session]], do: S.abort(tx, :session_expired)
    end

    unless disclosure_ms(tx, s.id) > 0, do: S.abort(tx, :authority_ended)
    :ok
  end

  def disclosure_ms(tx, id) do
    case S.rows(
           tx,
           "SELECT GREATEST(0,LEAST(30000,FLOOR(EXTRACT(EPOCH FROM " <>
             "(COALESCE(g.expires_at,b.expires_at)-clock_timestamp()))*1000)))::integer FROM " <>
             "acquisition_sessions s LEFT JOIN device_grants g ON " <>
             "g.encounter_id=s.encounter_id AND g.device_id=s.device_id AND " <>
             "g.profile=s.profile LEFT JOIN browser_sessions b ON b.id=s.browser_session " <>
             "WHERE " <>
             "s.id=$1",
           [id]
         ) do
      [[remaining]] when is_integer(remaining) -> remaining
      _ -> 0
    end
  end

  def snapshot!(tx, id, mode) do
    enc =
      case S.rows(tx, "SELECT encounter_id FROM acquisitions WHERE id=$1", [id]) do
        [[enc]] -> enc
        _ -> S.abort(tx, :unknown_acquisition)
      end

    {encounter_lock, lock, session_lock} = snapshot_locks(mode)

    [[patient, clinician, closed]] =
      S.rows(
        tx,
        "SELECT patient_actor,clinician_actor,closed_at FROM encounters WHERE id=$1" <>
          encounter_lock,
        [enc]
      )

    [[state, kind, principal, profile, parent]] =
      S.rows(
        tx,
        "SELECT state,source_kind,principal,profile,parent_acquisition_id FROM acquisitions " <>
          "WHERE id=$1" <>
          lock,
        [id]
      )

    case S.rows(
           tx,
           "SELECT " <>
             "boot,site,descriptors,generation,lease_hash,authority_state,connection_state," <>
             "expires_at,maximum_at,device_id,patient_actor,browser_session,final_inventory," <>
             "frozen_at,frozen_generation FROM acquisition_sessions WHERE id=$1" <>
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
        S.abort(tx, :session_missing)
    end
  end

  defp authorize_binding!(tx, bind, s, mode) do
    unless Policy.same_binding?(s, bind) and Serialization.sha256(bind.lease) == s.lease_hash,
      do: S.abort(tx, :stale_binding)

    authorize_source!(tx, s, mode)
  end

  def authorize_source!(tx, s, mode \\ :share) do
    unless is_nil(s.closed_at) and s.authority == "authorized", do: S.abort(tx, :authority_ended)

    case s.source_kind do
      "device" ->
        unless S.rows(
                 tx,
                 "SELECT c.device_id FROM device_credentials c JOIN device_grants g " <>
                   "USING(device_id) WHERE c.device_id=$1 AND g.encounter_id=$2 AND " <>
                   "g.profile=$3 AND NOT c.revoked AND NOT g.revoked" <>
                   source_lock(:device, mode),
                 [s.device, s.encounter, s.profile]
               ) == [[s.device]], do: S.abort(tx, :grant_denied)

      "browser" ->
        unless S.rows(
                 tx,
                 "SELECT id FROM browser_sessions WHERE id=$1 AND encounter_id=$2 AND " <>
                   "actor=$3 " <>
                   "AND role='patient' AND NOT revoked" <>
                   source_lock(:browser, mode),
                 [s.browser_session, s.encounter, s.principal]
               ) == [[s.browser_session]], do: S.abort(tx, :session_expired)
    end

    remaining = authority_ms(tx, s.id)
    unless remaining > 0, do: S.abort(tx, :authority_ended)
    remaining
  end

  defp source_lock(_, :read), do: ""
  defp source_lock(:device, _), do: " FOR SHARE OF g,c"
  defp source_lock(:browser, _), do: " FOR SHARE"

  # Sample clock_timestamp only after every narrower source/grant/session row is locked.
  def authority_ms(tx, id) do
    case S.rows(
           tx,
           "SELECT GREATEST(0,LEAST(30000,FLOOR(EXTRACT(EPOCH FROM " <>
             "(LEAST(s.expires_at,s.maximum_at,COALESCE(g.expires_at,s.maximum_at)," <>
             "COALESCE(b.expires_at,s.maximum_at))-clock_timestamp()))*1000)))::integer FROM " <>
             "acquisition_sessions s LEFT JOIN device_grants g ON " <>
             "g.encounter_id=s.encounter_id AND g.device_id=s.device_id AND " <>
             "g.profile=s.profile LEFT JOIN browser_sessions b ON b.id=s.browser_session " <>
             "WHERE " <>
             "s.id=$1",
           [id]
         ) do
      [[remaining]] -> remaining
      _ -> 0
    end
  end

  def heartbeat(db, bind, nonce) do
    if S.identifier?(nonce) do
      scoped(
        db,
        bind,
        fn tx, s ->
          unless(Policy.capturing?(s), do: S.abort(tx, :frozen_evidence))

          [[_lease_remaining]] =
            S.rows(
              tx,
              "UPDATE acquisition_sessions SET " <>
                "expires_at=LEAST(maximum_at,clock_timestamp()+interval '30 " <>
                "seconds'),connection_state='active' WHERE id=$1 RETURNING " <>
                "GREATEST(0,LEAST(30000,FLOOR(EXTRACT(EPOCH FROM " <>
                "(expires_at-clock_timestamp()))*1000)))::integer",
              [s.id]
            )

          stop =
            S.rows(
              tx,
              "SELECT ordinal FROM acquisition_facts WHERE acquisition_id=$1 AND " <>
                "kind='operator_stop' LIMIT 1",
              [s.id]
            ) != []

          %{nonce: nonce, remaining_ms: authority_ms(tx, s.id), stop_requested: stop}
        end,
        :heartbeat
      )
    else
      {:error, :invalid_nonce}
    end
  end
end
