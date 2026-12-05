defmodule MedFabric.Store.AcquisitionSessions.Settlement do
  @moduledoc false
  alias MedEx.{CanonicalJSON, ContractRules, Serialization}
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.AcquisitionSessions.Policy
  alias MedFabric.Store.{DeviceCommands, MeasurementEvents, Postgres}

  @max_attempts 33
  @snapshot_bytes 16_777_216
  @fact_rows 16_384

  def stop(db, enc, id, actor) do
    S.settlement(
      db,
      id,
      fn tx, s ->
        S.authorize_encounter!(tx, enc, actor, :clinician, :mutate, :share)
        unless s.encounter == enc and s.state == "capturing", do: S.abort(tx, :inactive)
        S.fact(tx, id, "operator_stop", %{"actor" => actor}, :settlement)
        begin_settlement!(tx, s, expiry_inventory(tx, s, id), "interrupted")
      end,
      :urgent,
      :update
    )
  end

  def completed(db, bind, final) do
    S.status_scoped(db, bind, fn tx, s ->
      unless is_nil(s.final_inventory) or s.final_inventory == final,
        do: S.abort(tx, :finish_conflict)

      case S.rows(tx, "SELECT state,disposition,blocked_reason FROM acquisitions WHERE id=$1", [
             s.id
           ]) do
        [["sealed", disposition, _]] ->
          [[digest, _]] =
            S.rows(tx, "SELECT digest,body FROM acquisition_manifests WHERE acquisition_id=$1", [
              s.id
            ])

          %{phase: "sealed", digest: digest, disposition: disposition}

        [[phase, _, reason]] ->
          %{phase: phase, reason: reason}
      end
    end)
  end

  @doc """
  Persist a PLX declaration before upload; close admission only after exact inventory
  verification.
  """
  def accept_final(db, bind, final, clock) do
    case S.scoped(db, bind, fn tx, s -> accept_inventory!(tx, s, final, clock) end, :update) do
      # Pending PLX is a committed declaration, not a rolled-back transaction.
      {:ok, :inventory_pending} -> {:error, :inventory_pending}
      result -> result
    end
  end

  defp accept_inventory!(tx, %{state: "capturing"} = session, final, clock) do
    unless is_nil(session.final_inventory) or session.final_inventory == final,
      do: S.abort(tx, :finish_conflict)

    case validate_inventory!(tx, session, final) do
      :pending ->
        persist_inventory!(tx, session, final, :ordinary)
        :inventory_pending

      :ok ->
        settle_inventory!(tx, session, final, clock)
    end
  end

  defp accept_inventory!(tx, session, final, _clock) do
    unless session.final_inventory == final, do: S.abort(tx, :finish_conflict)
    %{phase: session.state}
  end

  defp settle_inventory!(tx, session, final, clock) do
    S.fact(tx, session.id, "clock_freeze", clock, :settlement)

    interrupted =
      Enum.any?(session.descriptors, fn {name, _} ->
        match?([%{terminal_status: "interrupted"} | _], S.attempts(tx, session.id, name))
      end)

    begin_settlement!(tx, session, final, if(interrupted, do: "interrupted", else: "finished"))
  end

  defp persist_inventory!(_tx, %{final_inventory: prior}, final, _mode) when prior == final,
    do: :ok

  defp persist_inventory!(tx, s, final, mode) do
    S.charge!(tx, s.id, final, :inventory, mode, s.final_inventory)
    S.rows(tx, "UPDATE acquisition_sessions SET final_inventory=$2 WHERE id=$1", [s.id, final])
    :ok
  end

  defp begin_settlement!(tx, s, final, disposition) do
    # Authority loss or operator stop may settle only the actual durable prefix.
    # Retain the prior source declaration without treating it as acquired evidence.
    if s.final_inventory && s.final_inventory != final,
      do: S.fact(tx, s.id, "declared_inventory", s.final_inventory, :settlement)

    persist_inventory!(tx, s, final, :settlement)

    S.rows(tx, "UPDATE acquisitions SET state='settlement_pending',disposition=$2 WHERE id=$1", [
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
        S.abort(tx, :inventory_conflict)
    end
  end

  defp validate_inventory!(tx, s, final) do
    unless final == %{}, do: S.abort(tx, :invalid_inventory)

    Enum.each(s.descriptors, fn {name, _} ->
      case S.attempts(tx, s.id, name) do
        [%{state: state, terminal_status: status} | _]
        when state in ["terminal_recorded", "terminal"] and
               status in ["finished", "interrupted"] ->
          :ok

        _ ->
          S.abort(tx, :inventory_pending)
      end
    end)
  end

  defp plx_inventory_count!(tx, %{"count" => count, "digest" => digest} = final)
       when map_size(final) == 2 do
    with {:ok, n} when n <= 4096 <- Serialization.parse_uint64(count),
         true <- ContractRules.digest?(digest) do
      n
    else
      _ -> S.abort(tx, :invalid_inventory)
    end
  end

  defp plx_inventory_count!(tx, _), do: S.abort(tx, :invalid_inventory)

  @doc "Create the sole canonical immutable finalization input, atomically with finalizing."
  def freeze(tx, s) do
    unless Policy.freeze_ready?(s), do: S.abort(tx, :freeze_not_ready)

    unless S.rows(
             tx,
             "SELECT count(*) FROM stream_attempts WHERE acquisition_id=$1 AND attempt_state " <>
               "IN ('open','unknown')",
             [s.id]
           ) == [[0]], do: S.abort(tx, :prior_effect_not_quiescent)

    [[at]] = S.rows(tx, "SELECT clock_timestamp()", [])

    S.rows(
      tx,
      "UPDATE acquisition_sessions SET frozen_at=$2,frozen_generation=generation WHERE id=$1",
      [s.id, at]
    )

    s = %{s | frozen_at: at, frozen_generation: s.generation}

    streams = Map.new(Enum.sort(s.descriptors), &frozen_stream!(tx, s.id, &1))

    [[disposition]] = S.rows(tx, "SELECT disposition FROM acquisitions WHERE id=$1", [s.id])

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
            S.rows(
              tx,
              "SELECT request,result,state,fingerprint,readback_count,expires_at,updated_at " <>
                "FROM device_commands WHERE acquisition_id=$1 ORDER BY id",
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
      "facts" => S.facts(tx, s.id),
      "commands" => commands,
      "disposition" => disposition
    }

    bytes = CanonicalJSON.encode(value)

    unless map_size(streams) <= 2 and byte_size(bytes) <= @snapshot_bytes and
             length(value["inventory"]) <= 4096 and
             length(value["facts"]) + length(commands) <= @fact_rows,
           do: S.abort(tx, :snapshot_capacity)

    freeze_id = S.nonce()
    digest = Serialization.sha256(bytes)

    S.rows(
      tx,
      "INSERT INTO acquisition_frozen_inputs(acquisition_id,freeze_id,digest,bytes) " <>
        "VALUES($1,$2,$3,$4)",
      [s.id, freeze_id, digest, bytes]
    )

    S.rows(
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
    S.settlement(db, id, fn tx, s ->
      unless s.state == "finalizing", do: S.abort(tx, :verification_not_pending)
      verification_deadline!(tx, deadline)

      case S.rows(
             tx,
             "UPDATE acquisitions SET verification_attempts=verification_attempts+1 WHERE " <>
               "id=$1 AND verification_attempts<2 RETURNING verification_attempts",
             [id]
           ) do
        [[attempt]] ->
          [[freeze_id, digest, bytes]] =
            S.rows(
              tx,
              "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE " <>
                "acquisition_id=$1",
              [id]
            )

          {:raw, freeze_id, digest, bytes, attempt}

        _ ->
          S.rows(
            tx,
            "UPDATE acquisitions SET " <>
              "state='verification_blocked',blocked_reason='verification_retry_exhausted' " <>
              "WHERE id=$1",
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
    history = S.attempts(tx, id, name)
    if length(history) > @max_attempts, do: S.abort(tx, :snapshot_capacity)
    latest = Enum.find(history, &(!is_nil(&1.receipt)))

    unless is_nil(latest) or latest.state == "terminal_recorded" or
             (latest.state == "quiescent" and latest.receipt["durable_sequence"] == "0" and
                latest.receipt["durable_sample"] == "0"),
           do: S.abort(tx, :unclosed_prefix)

    if latest && latest.terminal_status == "failed", do: S.abort(tx, :failed_terminal)

    {name,
     %{
       "descriptor" => descriptor,
       "attempts" => Enum.map(history, &(Map.drop(&1, [:index, :digest]) |> canonical()))
     }}
  end

  defp frozen_authority(tx, %{source_kind: "device"} = s) do
    [[revoked, credential_revoked, expires, actor]] =
      S.rows(
        tx,
        "SELECT g.revoked,c.revoked,g.expires_at,g.authorized_by FROM device_grants g JOIN " <>
          "device_credentials c USING(device_id) WHERE g.encounter_id=$1 AND g.device_id=$2 " <>
          "AND g.profile=$3",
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
      S.rows(tx, "SELECT revoked,expires_at FROM browser_sessions WHERE id=$1", [
        s.browser_session
      ])

    %{"browser_revoked" => revoked, "browser_expires_at" => DateTime.to_iso8601(expires)}
  end

  defp decode_frozen_input(freeze_id, digest, bytes, attempt) do
    with {:ok, value} <- CanonicalJSON.decode(bytes, CanonicalJSON.limits(@snapshot_bytes, 8_388_608)),
         true <- Serialization.sha256(bytes) == digest do
      {:ok, %{freeze_id: freeze_id, digest: digest, value: value, attempt: attempt}}
    else
      _ -> {:error, :frozen_input_corrupt}
    end
  end

  @doc "Resource refusal consumes the same two-attempt budget as actual verification."
  @spec verification_resource_refused(term(), binary(), term()) :: {:ok, :ok} | {:error, term()}
  def verification_resource_refused(db, id, reason) do
    S.settlement(db, id, fn tx, s ->
      if s.state in ["settlement_pending", "finalizing"] do
        {code, phase} = resource_refusal(s.frozen_at, reason)

        S.rows(
          tx,
          "UPDATE acquisitions SET " <>
            "verification_attempts=LEAST(2,verification_attempts+1),state=CASE WHEN " <>
            "verification_attempts>=1 THEN $3 ELSE state END,blocked_reason=$2 WHERE id=$1",
          [id, code, phase]
        )
      end

      :ok
    end)
  end

  defp resource_refusal(nil, _reason), do: {"settlement_resource_capacity", "integrity_blocked"}
  defp resource_refusal(_frozen_at, reason), do: {bounded_reason(reason), "verification_blocked"}

  def verification_failed(db, id, reason, transient?) do
    S.settlement(db, id, fn tx, s ->
      if s.state == "settlement_pending",
        do:
          S.rows(
            tx,
            "UPDATE acquisitions SET state='integrity_blocked',blocked_reason=$2 WHERE id=$1",
            [id, bounded_reason(reason)]
          )

      if s.state == "finalizing" do
        S.rows(
          tx,
          "UPDATE acquisitions SET state=CASE WHEN $3 AND verification_attempts<2 THEN " <>
            "'finalizing' WHEN $3 THEN 'verification_blocked' ELSE 'integrity_blocked' " <>
            "END,blocked_reason=$2 WHERE id=$1",
          [id, bounded_reason(reason), transient?]
        )
      end

      :ok
    end)
  end

  def verification_uncertain(db, id, reason) do
    S.settlement(db, id, fn tx, s ->
      phase = if is_nil(s.frozen_at), do: "integrity_blocked", else: "verification_blocked"

      unless s.state == "sealed",
        do:
          S.rows(tx, "UPDATE acquisitions SET state=$2,blocked_reason=$3 WHERE id=$1", [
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
    S.settlement(
      db,
      id,
      fn tx, s ->
        S.authorize_encounter!(tx, enc, actor, :clinician, :mutate, :share)

        unless s.encounter == enc and s.state == "verification_blocked" and
                 not is_nil(s.frozen_at) and
                 is_binary(expected_digest) and
                 S.rows(
                   tx,
                   "SELECT digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
                   [
                     id
                   ]
                 ) == [[expected_digest]],
               do: S.abort(tx, :retry_denied)

        S.rows(
          tx,
          "UPDATE acquisitions SET " <>
            "state='finalizing',verification_attempts=0,blocked_reason=NULL WHERE id=$1",
          [id]
        )

        :ok
      end,
      :ordinary,
      :update
    )
  end

  @doc """
  The single compare-and-promote transaction. All bytes have been independently verified before
  entry.
  """
  def promote(db, id, proof, deadline) do
    # These immutable terms need no database lock. Keep their potentially
    # large canonical encodings outside the bounded control transaction.
    with :ok <- validate_promotion_digests(proof) do
      S.settlement(db, id, fn tx, s ->
        promote_locked(tx, s, id, proof, deadline)
      end)
    end
  end

  defp validate_promotion_digests(proof) do
    cond do
      Serialization.digest(proof.manifest) != proof.digest ->
        {:error, :promotion_conflict}

      Enum.any?(proof.outputs, fn {_, out} ->
        Serialization.digest(out.index) != out.digest
      end) ->
        {:error, :terminal_conflict}

      true ->
        :ok
    end
  end

  defp promote_locked(tx, session, id, proof, deadline) do
    S.writable!(tx)

    unless RootAuthority.check(proof.root_owner, proof.root, %{
             root: proof.root,
             token: proof.root_token
           }) == :ok,
           do: S.abort(tx, :root_ownership_lost)

    unless S.rows(
             tx,
             "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
             [id]
           ) == [[proof.freeze_id, proof.frozen_digest]], do: S.abort(tx, :snapshot_changed)

    case S.rows(tx, "SELECT digest FROM acquisition_manifests WHERE acquisition_id=$1", [id]) do
      [[digest]] ->
        if digest == proof.digest and session.state == "sealed",
          do: digest,
          else: S.abort(tx, :manifest_conflict)

      [] ->
        verification_deadline!(tx, deadline)
        promote_manifest!(tx, session, id, proof, deadline)
    end
  end

  defp promote_manifest!(tx, s, id, proof, deadline) do
    unless s.state == "finalizing" and proof.manifest["acquisition"] == id and
             proof.manifest["freeze_id"] == proof.freeze_id and
             proof.manifest["frozen_digest"] == proof.frozen_digest,
           do: S.abort(tx, :promotion_conflict)

    expected = expected_terminal_set(tx, s)
    verify_terminal_set!(tx, proof, expected)
    Enum.each(expected, &verify_absence!(tx, proof.manifest, &1))
    verification_deadline!(tx, deadline)
    Enum.each(proof.outputs, &promote_output!(tx, proof.manifest, &1))

    S.rows(
      tx,
      "INSERT INTO " <>
        "acquisition_manifests(acquisition_id,encounter_id,digest,body,freeze_id," <>
        "frozen_digest) VALUES($1,$2,$3,$4,$5,$6)",
      [id, s.encounter, proof.digest, proof.manifest, proof.freeze_id, proof.frozen_digest]
    )

    S.rows(
      tx,
      "UPDATE acquisitions SET state='sealed',blocked_reason=NULL WHERE id=$1 AND " <>
        "state='finalizing'",
      [id]
    )

    proof.digest
  end

  defp verification_deadline!(tx, deadline) do
    unless is_integer(deadline) and System.monotonic_time(:millisecond) < deadline,
      do: S.abort(tx, :verification_deadline)
  end

  defp expected_terminal_set(tx, session) do
    Map.new(session.descriptors, fn {name, _} ->
      latest = Enum.find(S.attempts(tx, session.id, name), &(!is_nil(&1.receipt)))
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
           do: S.abort(tx, :terminal_set_changed)

    required = for {name, {_, _, "terminal_recorded", _, _}} <- expected, do: name

    unless Enum.sort(Map.keys(proof.outputs)) == Enum.sort(required),
      do: S.abort(tx, :terminal_set_changed)
  end

  defp verify_absence!(tx, manifest, {name, :absent}) do
    unless manifest["streams"][name] == %{"state" => "no_evidence"} and
             manifest["disposition"] == "interrupted",
           do: S.abort(tx, :absence_conflict)
  end

  defp verify_absence!(tx, manifest, {name, {_, receipt, "quiescent", _, _}}) do
    unless receipt["durable_sequence"] == "0" and receipt["durable_sample"] == "0",
      do: S.abort(tx, :absence_conflict)

    verify_absence!(tx, manifest, {name, :absent})
  end

  defp verify_absence!(_, _, _), do: :ok

  defp promote_output!(tx, manifest, {name, out}) do
    unless manifest["streams"][name]["digest"] == out.digest and
             manifest["streams"][name]["index"] == out.index,
           do: S.abort(tx, :index_binding_changed)

    case S.rows(
           tx,
           "SELECT receipt,attempt_state,terminal_status,terminal_reason FROM stream_attempts " <>
             "WHERE fence=$1 FOR UPDATE",
           [out.fence]
         ) do
      [[receipt, "terminal_recorded", status, reason]] when receipt == out.receipt ->
        promote_terminal!(tx, out, status, reason)

      _ ->
        S.abort(tx, :terminal_conflict)
    end
  end

  defp promote_terminal!(tx, out, status, reason) do
    unless out.index["terminal"] == status and out.index["terminal_reason"] == reason,
      do: S.abort(tx, :terminal_conflict)

    S.rows(
      tx,
      "UPDATE stream_attempts SET attempt_state='terminal',sealed_index=$2,index_digest=$3 " <>
        "WHERE fence=$1",
      [out.fence, out.index, out.digest]
    )
  end

  def block_acquisition(db, id, reason) do
    S.settlement(db, id, fn tx, s ->
      unless s.state == "sealed",
        do:
          S.rows(
            tx,
            "UPDATE acquisitions SET state='integrity_blocked',blocked_reason=$2 WHERE id=$1",
            [id, bounded_reason(reason)]
          )

      :ok
    end)
  end

  def expiring(db),
    do:
      for(
        [id] <-
          S.rows(
            db,
            "SELECT s.id FROM acquisition_sessions s JOIN acquisitions a USING(id) JOIN " <>
              "encounters e ON e.id=s.encounter_id WHERE a.state IN " <>
              "('capturing','settlement_pending') AND (s.authority_state<>'authorized' OR " <>
              "s.expires_at<=clock_timestamp() OR s.maximum_at<=clock_timestamp() OR " <>
              "e.closed_at IS NOT NULL OR (s.device_id IS NOT NULL AND EXISTS(SELECT 1 FROM " <>
              "device_credentials c JOIN device_grants g USING(device_id) WHERE " <>
              "c.device_id=s.device_id AND g.encounter_id=s.encounter_id AND " <>
              "g.profile=s.profile AND (c.revoked OR g.revoked OR " <>
              "g.expires_at<=clock_timestamp()))) OR (s.browser_session IS NOT NULL AND " <>
              "EXISTS(SELECT 1 FROM browser_sessions b WHERE b.id=s.browser_session AND " <>
              "(b.revoked OR b.expires_at<=clock_timestamp())))) LIMIT 64",
            []
          ),
        do: id
      )

  def expire_unadmitted(db) do
    ids =
      S.rows(
        db,
        "SELECT a.id,a.encounter_id FROM acquisitions a JOIN encounters e ON " <>
          "e.id=a.encounter_id WHERE a.state='reserved' AND NOT EXISTS(SELECT 1 FROM " <>
          "acquisition_sessions s WHERE s.id=a.id) AND " <>
          "(a.created_at<clock_timestamp()-interval '30 seconds' OR e.closed_at IS NOT NULL) " <>
          "ORDER BY a.encounter_id,a.id LIMIT 64",
        []
      )

    Enum.each(ids, fn [id, enc] ->
      Postgres.transaction(
        db,
        fn tx ->
          S.rows(tx, "SELECT id FROM encounters WHERE id=$1 FOR UPDATE", [enc])

          S.rows(
            tx,
            "UPDATE acquisitions SET " <>
              "state='integrity_blocked',blocked_reason='unadmitted_expiry'," <>
              "disposition='no_evidence' WHERE id=$1 AND state='reserved' AND NOT " <>
              "EXISTS(SELECT 1 FROM acquisition_sessions WHERE id=$1)",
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
    S.settlement(
      db,
      id,
      fn tx, s ->
        if id in expiring(tx) do
          S.rows(
            tx,
            "UPDATE acquisition_sessions SET " <>
              "authority_state='expired',generation=generation+1," <>
              "connection_state='disconnected' WHERE id=$1 AND authority_state='authorized'",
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
    S.settlement(
      db,
      id,
      fn tx, s ->
        unless s.authority != "authorized" or s.state == "settlement_pending",
          do: S.abort(tx, :still_authorized)

        if s.state == "capturing" do
          S.fact(tx, id, "clock_freeze", clock, :settlement)

          S.fact(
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
    S.settlement(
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

  defp bounded_reason(reason),
    do: reason |> inspect(limit: 8, printable_limit: 180) |> String.slice(0, 256)
end
