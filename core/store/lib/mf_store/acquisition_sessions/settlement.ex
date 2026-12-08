defmodule MedFabric.Store.AcquisitionSessions.Settlement do
  @moduledoc false
  alias MedEx.{CanonicalJSON, ContractRules, Serialization}
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.AcquisitionSessions.Policy
  alias MedFabric.Store.{DeviceCommands, MeasurementEvents}

  @max_attempts 33
  @snapshot_bytes 16_777_216
  @fact_rows 16_384

  def stop(db, enc, id, actor) do
    S.settlement(
      db,
      id,
      fn tx, s ->
        S.writable!(tx)
        S.authorize_encounter!(tx, enc, actor, :clinician, :mutate, :share)
        unless s.encounter == enc and s.state == "capturing", do: S.abort(tx, :inactive)
        S.fact(tx, id, "operator_stop", %{"actor" => actor}, :settlement)
        begin_settlement!(tx, s, expiry_inventory(tx, s, id), "interrupted")
      end,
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

    S.rows(
      tx,
      "UPDATE acquisitions SET state='settlement_pending',disposition=$2,settlement_next_due_at=clock_timestamp() WHERE id=$1",
      [
        s.id,
        disposition
      ]
    )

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

  @doc "Freeze canonical input under the armed settlement run; read back on lost COMMIT reply."
  def freeze_settlement(db, id, run_id, deadline) do
    case S.settlement(db, id, fn tx, s ->
           S.writable!(tx)
           verification_deadline!(tx, deadline)
           assert_run!(tx, id, run_id)
           freeze(tx, s)
         end) do
      {:error, :commit_unknown} -> confirm_frozen(db, id, run_id)
      result -> result
    end
  end

  defp confirm_frozen(db, id, run_id) do
    result =
      S.settlement(db, id, fn tx, s ->
        S.writable!(tx)
        assert_run!(tx, id, run_id)

        unless s.state == "finalizing" and not is_nil(s.frozen_at),
          do: S.abort(tx, :commit_unknown)

        case S.rows(
               tx,
               "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
               [id]
             ) do
          [[freeze_id, digest, bytes]] -> {:raw, freeze_id, digest, bytes, 0}
          _ -> S.abort(tx, :commit_unknown)
        end
      end)
      |> decode_frozen_result()

    case result do
      {:ok, frozen} -> {:ok, Map.take(frozen, [:freeze_id, :digest, :value])}
      {:error, :durability_policy_violation} = error -> error
      _ -> {:error, :commit_unknown}
    end
  end

  defp canonical(%DateTime{} = t), do: DateTime.to_iso8601(t)
  defp canonical(v) when is_integer(v), do: to_string(v)
  defp canonical(v) when is_list(v), do: Enum.map(v, &canonical/1)
  defp canonical(v) when is_map(v), do: Map.new(v, fn {k, x} -> {to_string(k), canonical(x)} end)
  defp canonical(v) when is_atom(v) and v not in [nil, true, false], do: to_string(v)
  defp canonical(v), do: v

  defp settlement_control(db, id, fun) do
    S.write(db, fn tx -> fun.(tx, S.snapshot!(tx, id, :settlement)) end, timeout: 2_000)
  end

  @doc "Arm a single due run durably before slot admission or physical work."
  def begin_settlement_work(db, id, run_id) do
    settlement_control(db, id, fn tx, s ->
      S.writable!(tx)

      unless S.identifier?(run_id) and s.state in ["settlement_pending", "finalizing"],
        do: S.abort(tx, :settlement_not_pending)

      case S.rows(
             tx,
             "UPDATE acquisitions SET settlement_run_id=$2," <>
               "settlement_failure_class='work_started',settlement_failures=LEAST(settlement_failures+1,1000000)," <>
               "settlement_next_due_at=clock_timestamp()+CASE WHEN settlement_failures=0 THEN interval '15 seconds' ELSE interval '60 seconds' END " <>
               "WHERE id=$1 AND settlement_run_id IS NULL AND settlement_next_due_at<=clock_timestamp() RETURNING settlement_failures",
             [id, run_id]
           ) do
        [[_]] -> run_id
        _ -> S.abort(tx, :settlement_not_due)
      end
    end)
  end

  @doc "Check the exact armed token under writable policy before physical work."
  def confirm_settlement_work(db, id, run_id) do
    S.settlement(db, id, fn tx, _ ->
      S.writable!(tx)
      # The validated schema binds every non-null token to an armed phase.
      assert_run!(tx, id, run_id)
      run_id
    end)
  end

  def assert_run!(tx, id, run_id) do
    unless is_binary(run_id) and
             S.rows(tx, "SELECT settlement_run_id FROM acquisitions WHERE id=$1", [id]) == [
               [run_id]
             ],
           do: S.abort(tx, :settlement_run_changed)

    :ok
  end

  def begin_verification(db, id, run_id, deadline) do
    S.settlement(db, id, fn tx, s ->
      assert_run!(tx, id, run_id)
      unless s.state == "finalizing", do: S.abort(tx, :verification_not_pending)
      verification_deadline!(tx, deadline)

      [[freeze_id, digest, bytes, attempts]] =
        S.rows(
          tx,
          "SELECT f.freeze_id,f.digest,f.bytes,a.verification_attempts FROM acquisition_frozen_inputs f " <>
            "JOIN acquisitions a ON a.id=f.acquisition_id WHERE f.acquisition_id=$1",
          [id]
        )

      {:raw, freeze_id, digest, bytes, attempts}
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
    with true <- Serialization.sha256(bytes) == digest,
         {:ok, value} <-
           CanonicalJSON.decode_evidence(bytes, CanonicalJSON.limits(@snapshot_bytes, 8_388_608)) do
      {:ok, %{freeze_id: freeze_id, digest: digest, value: value, attempt: attempt}}
    else
      {:error, :mej1_capacity} -> {:error, {:read_failed, :mej1_capacity}}
      _ -> {:error, :frozen_input_corrupt}
    end
  end

  @doc "Complete exactly the retired run. Never call from a timeout or a live worker."
  def finish_settlement_work(db, id, run_id, result) do
    case settlement_control(db, id, fn tx, s ->
           S.writable!(tx)
           finish_retired_run!(tx, s, run_id, result)
         end) do
      {:error, :commit_unknown} -> confirm_retired(db, id, result)
      outcome -> outcome
    end
  end

  @doc "Reconcile a retired run whose earlier finish transaction had an unknown COMMIT."
  def reconcile_settlement_work(db, id, run_id, result) do
    case settlement_control(db, id, fn tx, s ->
           S.writable!(tx)
           reconcile_retired_run!(tx, s, run_id, result)
         end) do
      {:error, :commit_unknown} -> confirm_retired(db, id, result)
      outcome -> outcome
    end
  end

  defp reconcile_retired_run!(tx, %{state: "sealed"} = s, run_id, result) do
    case result do
      {:error, {:promotion_unknown, _}} ->
        finish_retired_run!(tx, s, run_id, result)

      {:error, _} ->
        reconcile_sealed_successor!(tx, s.id, result)

      _ ->
        finish_retired_run!(tx, s, run_id, result)
    end
  end

  defp reconcile_retired_run!(tx, s, run_id, result) when is_binary(run_id) do
    case S.rows(tx, "SELECT settlement_run_id FROM acquisitions WHERE id=$1", [s.id]) do
      [[^run_id]] ->
        finish_retired_run!(tx, s, run_id, result)

      [[nil]] ->
        if retired_disposition?(tx, s, result) or
             (s.state in ["settlement_pending", "finalizing", "verification_blocked"] and
                result == {:error, :settlement_reservation_unconfirmed} and
                not failed_terminal?(tx, s.id)),
           do: :retired_no_claim,
           else: S.abort(tx, :unconfirmed_settlement_result)

      [[successor]] when is_binary(successor) ->
        # A different authorized run can only be observed after the old token
        # was cleared. Never finish the successor or claim a promotion.
        reconcile_successor!(tx, s.id, result)

      _ ->
        S.abort(tx, :settlement_run_changed)
    end
  end

  defp reconcile_retired_run!(tx, _s, _run_id, _result),
    do: S.abort(tx, :settlement_run_changed)

  defp reconcile_sealed_successor!(tx, id, result) do
    with [[digest]] <-
           S.rows(tx, "SELECT digest FROM acquisition_manifests WHERE acquisition_id=$1", [id]),
         true <- sealed_candidate?(tx, id, digest) do
      reconcile_successor!(tx, id, result)
    else
      _ -> S.abort(tx, :unconfirmed_settlement_result)
    end
  end

  defp reconcile_successor!(tx, _id, {:error, {:promotion_unknown, _}}),
    do: S.abort(tx, :unconfirmed_settlement_result)

  defp reconcile_successor!(tx, id, {:error, _}) do
    if failed_terminal?(tx, id),
      do: S.abort(tx, :unconfirmed_settlement_result),
      else: :retired_no_claim
  end

  defp reconcile_successor!(tx, _id, _result),
    do: S.abort(tx, :unconfirmed_settlement_result)

  # The caller has positively retired the worker. Read current disposition
  # under the acquisition lock; relinquishing the slot makes no history claim.
  defp confirm_retired(db, id, result) do
    case settlement_control(db, id, &confirm_retired!(&1, &2, result)) do
      {:ok, :retired_no_claim} = outcome -> outcome
      {:error, :durability_policy_violation} = error -> error
      _ -> {:error, :commit_unknown}
    end
  end

  defp confirm_retired!(tx, s, result) do
    S.writable!(tx)
    unless retired_disposition?(tx, s, result), do: S.abort(tx, :commit_unknown)
    :retired_no_claim
  end

  defp retired_disposition?(tx, %{state: "sealed", id: id}, {:ok, digest}) do
    sealed_candidate?(tx, id, digest) and not failed_terminal?(tx, id)
  end

  defp retired_disposition?(
         tx,
         %{state: "sealed", id: id},
         {:error, {:promotion_unknown, digest}}
       )
       when is_binary(digest) do
    sealed_candidate?(tx, id, digest) and not failed_terminal?(tx, id)
  end

  defp retired_disposition?(tx, s, {:error, reason}) do
    repaired_or_capacity =
      S.rows(
        tx,
        """
        SELECT id FROM acquisitions WHERE id=$1 AND settlement_run_id IS NULL AND (
          (state IN ('settlement_pending','finalizing') AND settlement_failure_class='capacity'
            AND settlement_failures=0 AND settlement_next_due_at IS NOT NULL) OR
          (state IN ('finalizing','verification_blocked') AND settlement_failure_class='repairable'
            AND settlement_failures=0 AND verification_attempts>0 AND blocked_reason IS NOT NULL
            AND (settlement_next_due_at IS NULL) = (state='verification_blocked')) OR
          (state='integrity_blocked' AND settlement_failure_class='integrity' AND blocked_reason IS NOT NULL))
        """,
        [s.id]
      ) == [[s.id]] and (s.state == "integrity_blocked" or not failed_terminal?(tx, s.id))

    rearmed_repair =
      reason in [:manifest_capacity, :snapshot_capacity] and not failed_terminal?(tx, s.id) and
        S.rows(
          tx,
          """
          SELECT a.id FROM acquisitions a JOIN acquisition_frozen_inputs f ON f.acquisition_id=a.id
          WHERE a.id=$1 AND a.state='finalizing' AND a.settlement_run_id IS NULL
            AND a.settlement_failure_class IS NULL AND a.settlement_failures=0
            AND a.verification_attempts=0 AND a.blocked_reason IS NULL
            AND a.settlement_next_due_at IS NOT NULL
          """,
          [s.id]
        ) == [[s.id]]

    repaired_or_capacity or rearmed_repair
  end

  defp retired_disposition?(_tx, _s, _result), do: false

  # Promotion clears the token in its own transaction. Confirm the exact
  # accepted candidate, not the historical identity of the promoting run.
  defp finish_retired_run!(tx, %{state: "sealed"} = s, _run_id, {:ok, digest})
       when is_binary(digest) do
    unless sealed_candidate?(tx, s.id, digest) and not failed_terminal?(tx, s.id),
      do: S.abort(tx, :unconfirmed_settlement_result)

    :ok
  end

  defp finish_retired_run!(
         tx,
         %{state: "sealed"} = s,
         _run_id,
         {:error, {:promotion_unknown, digest}}
       )
       when is_binary(digest) do
    unless sealed_candidate?(tx, s.id, digest) and not failed_terminal?(tx, s.id),
      do: S.abort(tx, :unconfirmed_settlement_result)

    :retired_no_claim
  end

  defp finish_retired_run!(tx, %{state: "sealed"}, _run_id, _result),
    do: S.abort(tx, :unconfirmed_settlement_result)

  defp finish_retired_run!(tx, s, run_id, result) do
    assert_run!(tx, s.id, run_id)

    if failed_terminal?(tx, s.id),
      do: block_failed_terminal!(tx, s.id, run_id),
      else: finish_run!(tx, s, run_id, result)
  end

  defp sealed_candidate?(tx, id, digest) do
    S.rows(
      tx,
      "SELECT m.digest FROM acquisitions a JOIN acquisition_manifests m ON m.acquisition_id=a.id " <>
        "JOIN acquisition_frozen_inputs f ON f.acquisition_id=a.id " <>
        "WHERE a.id=$1 AND a.state='sealed' AND a.settlement_run_id IS NULL " <>
        "AND m.freeze_id=f.freeze_id AND m.frozen_digest=f.digest " <>
        "AND m.body->>'acquisition'=a.id AND m.body->>'freeze_id'=f.freeze_id " <>
        "AND m.body->>'frozen_digest'=f.digest",
      [id]
    ) == [[digest]]
  end

  defp finish_run!(tx, s, run_id, {:error, reason})
       when reason in [
              :verification_busy,
              :verification_resource_capacity,
              :root_resource_capacity,
              :root_entry_capacity,
              :root_allocation_unknown,
              :artifact_inventory_capacity,
              :resource_measurement_changed,
              :settlement_reservation_unconfirmed,
              :settlement_snapshot_changed,
              :verification_deadline,
              :admission_expired,
              :database_unavailable,
              :backend_unavailable,
              :effect_in_flight,
              :root_maintenance,
              :root_scope_unavailable,
              :writer_active,
              :prior_owner_alive,
              :change_stamp_unavailable,
              :restore_reconciliation_required,
              :freeze_commit_unknown
            ] do
    unless S.rows(
             tx,
             "UPDATE acquisitions SET settlement_run_id=NULL,settlement_failures=0," <>
               "settlement_failure_class='capacity',settlement_next_due_at=clock_timestamp()+interval '15 seconds' WHERE id=$1 AND settlement_run_id=$2 RETURNING id",
             [s.id, run_id]
           ) == [[s.id]], do: S.abort(tx, :settlement_run_changed)

    :ok
  end

  defp finish_run!(tx, %{state: "finalizing"} = s, run_id, {:error, {:promotion_unknown, digest}})
       when is_binary(digest),
       do: finish_run!(tx, s, run_id, {:error, :database_unavailable})

  defp finish_run!(tx, s, run_id, {:error, {kind, _}})
       when kind in [:read_failed, :retired_unknown],
       do: finish_run!(tx, s, run_id, {:error, :database_unavailable})

  defp finish_run!(tx, s, run_id, {:error, {:not_committed, reason}})
       when reason in [
              :expired,
              :admission_expired,
              :writer_active,
              :root_maintenance,
              :effect_in_flight,
              :root_scope_unavailable
            ],
       do: finish_run!(tx, s, run_id, {:error, :database_unavailable})

  defp finish_run!(tx, %{state: "finalizing"} = s, run_id, {:error, reason})
       when reason in [:manifest_capacity, :snapshot_capacity] do
    unless S.rows(
             tx,
             "UPDATE acquisitions SET settlement_run_id=NULL,settlement_failures=0," <>
               "verification_attempts=LEAST(2,verification_attempts+1)," <>
               "state=CASE WHEN verification_attempts>=1 THEN 'verification_blocked' ELSE state END," <>
               "settlement_failure_class='repairable',blocked_reason=$2," <>
               "settlement_next_due_at=CASE WHEN verification_attempts>=1 THEN NULL ELSE clock_timestamp()+interval '60 seconds' END WHERE id=$1 AND settlement_run_id=$3 RETURNING id",
             [s.id, bounded_reason(reason), run_id]
           ) == [[s.id]], do: S.abort(tx, :settlement_run_changed)

    :ok
  end

  # A SQL outcome does not establish physical retirement or corruption. The
  # caller must still prove retirement; unresolved commits must be reconciled.
  defp finish_run!(tx, _s, _run_id, {:error, :commit_unknown}),
    do: S.abort(tx, :unconfirmed_settlement_result)

  defp finish_run!(tx, _s, _run_id, {:error, :durability_policy_violation}),
    do: S.abort(tx, :durability_policy_violation)

  defp finish_run!(tx, s, run_id, {:error, reason})
       when reason in [{:not_submitted, :unavailable}, {:projection_unknown, :commit_unknown}],
       do: finish_run!(tx, s, run_id, {:error, :database_unavailable})

  defp finish_run!(tx, s, run_id, {:error, {:rollback, kind, _}})
       when kind in [:contention, :cancelled],
       do: finish_run!(tx, s, run_id, {:error, :database_unavailable})

  defp finish_run!(tx, _s, _run_id, {:error, {:rollback, _, _}}),
    do: S.abort(tx, :unconfirmed_settlement_result)

  defp finish_run!(tx, s, run_id, {:error, reason})
       when reason in [
              :failed_terminal,
              :frozen_input_corrupt,
              :unverified_inventory,
              :inventory_conflict,
              :invalid_finish,
              :invalid_inventory,
              :unverified_stream,
              :manifest_conflict,
              :unsafe_manifest,
              :promotion_conflict,
              :terminal_conflict,
              :terminal_set_changed,
              :absence_conflict,
              :index_binding_changed,
              :closure_capacity_exhausted,
              :snapshot_capacity,
              :evidence_capacity,
              :unclosed_prefix,
              :unaccounted_physical_progress,
              :frozen_receipt_changed,
              :invalid_journal_record,
              :corrupt_chunk_preamble,
              :journal_header,
              :journal_digest,
              :missing_committed_record,
              :unverified_receipt,
              :invalid_predecessor,
              :predecessor_mismatch,
              :conflicting_index,
              :object_digest,
              :invalid_object,
              :unsupported_storage_layout,
              :missing_chunk,
              :record_after_terminal,
              :empty_interior_chunk,
              :aggregate_limit,
              :identity_mismatch,
              :invalid_mej1,
              :missing_terminal,
              :verification_retry_exhausted
            ] do
    unless S.rows(
             tx,
             "UPDATE acquisitions SET state='integrity_blocked',blocked_reason=$2," <>
               "settlement_run_id=NULL,settlement_next_due_at=NULL,settlement_failure_class='integrity' WHERE id=$1 AND settlement_run_id=$3 RETURNING id",
             [s.id, bounded_reason(reason), run_id]
           ) == [[s.id]], do: S.abort(tx, :settlement_run_changed)

    :ok
  end

  defp finish_run!(tx, _s, _run_id, _), do: S.abort(tx, :unconfirmed_settlement_result)

  def stranded_runs?(db) do
    S.rows(
      db,
      "SELECT EXISTS(SELECT 1 FROM acquisitions WHERE settlement_run_id IS NOT NULL)",
      []
    ) == [[true]]
  end

  @doc "Cold-recovery only, after exact physical proof and before runtime admission."
  def recover_interrupted_runs(db), do: recover_interrupted_page(db, "")

  defp recover_interrupted_page(db, cursor) do
    case S.rows(
           db,
           "SELECT id,settlement_run_id FROM acquisitions WHERE settlement_run_id IS NOT NULL " <>
             "AND id>$1 ORDER BY id LIMIT 64",
           [cursor]
         ) do
      [] ->
        # Admission is excluded during cold recovery. An armed row behind
        # the cursor would violate that precondition; never certify readiness.
        if stranded_runs?(db), do: {:error, :settlement_run_changed}, else: :ok

      ids ->
        with :ok <- normalize_interrupted_page(db, ids) do
          [last_id, _] = List.last(ids)
          recover_interrupted_page(db, last_id)
        end
    end
  end

  defp normalize_interrupted_page(db, ids) do
    Enum.reduce_while(ids, :ok, fn [id, token], :ok ->
      case normalize_interrupted_run(db, id, token) do
        {:ok, :ok} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp normalize_interrupted_run(db, id, token) do
    case S.settlement(db, id, fn tx, _session -> recover_interrupted_run(tx, id, token) end) do
      {:error, :commit_unknown} -> confirm_recovered_run(db, id)
      outcome -> outcome
    end
  end

  defp confirm_recovered_run(db, id) do
    result =
      S.settlement(db, id, fn tx, s ->
        S.writable!(tx)
        unless recovered_disposition?(tx, s, id), do: S.abort(tx, :commit_unknown)
        :ok
      end)

    case result do
      {:ok, :ok} = ok -> ok
      {:error, :durability_policy_violation} = error -> error
      _ -> {:error, :commit_unknown}
    end
  end

  defp recovered_disposition?(tx, %{state: "integrity_blocked"}, id) do
    failed_terminal?(tx, id) and
      S.rows(
        tx,
        "SELECT id FROM acquisitions WHERE id=$1 AND settlement_run_id IS NULL " <>
          "AND settlement_failure_class='integrity' AND blocked_reason='failed_terminal' " <>
          "AND settlement_next_due_at IS NULL",
        [id]
      ) == [[id]]
  end

  defp recovered_disposition?(tx, %{state: state}, id)
       when state in ["settlement_pending", "finalizing"] do
    not failed_terminal?(tx, id) and
      S.rows(
        tx,
        """
        SELECT id FROM acquisitions WHERE id=$1 AND settlement_run_id IS NULL AND (
          (settlement_failure_class='interrupted_worker' AND settlement_failures IN (1,2)
            AND settlement_next_due_at IS NOT NULL) OR
          (settlement_failure_class='operator_retry_required' AND settlement_failures>=3
            AND settlement_next_due_at IS NULL))
        """,
        [id]
      ) == [[id]]
  end

  defp recovered_disposition?(_tx, _s, _id), do: false

  defp recover_interrupted_run(tx, id, token) do
    S.writable!(tx)
    assert_run!(tx, id, token)

    if failed_terminal?(tx, id) do
      block_failed_terminal!(tx, id, token)
    else
      unless S.rows(
               tx,
               "UPDATE acquisitions SET settlement_run_id=NULL," <>
                 "settlement_failure_class=CASE WHEN settlement_failures>=3 THEN 'operator_retry_required' ELSE 'interrupted_worker' END," <>
                 "settlement_next_due_at=CASE WHEN settlement_failures>=3 THEN NULL WHEN settlement_failures=1 THEN clock_timestamp()+interval '15 seconds' ELSE clock_timestamp()+interval '60 seconds' END WHERE id=$1 AND settlement_run_id=$2 RETURNING id",
               [id, token]
             ) == [[id]], do: S.abort(tx, :settlement_run_changed)
    end

    :ok
  end

  defp failed_terminal?(tx, id) do
    S.rows(
      tx,
      "SELECT EXISTS(SELECT 1 FROM stream_attempts WHERE acquisition_id=$1 " <>
        "AND terminal_status='failed' AND receipt IS NOT NULL)",
      [id]
    ) == [[true]]
  end

  defp block_failed_terminal!(tx, id, token) do
    unless S.rows(
             tx,
             "UPDATE acquisitions SET state='integrity_blocked',blocked_reason='failed_terminal'," <>
               "settlement_run_id=NULL,settlement_next_due_at=NULL,settlement_failure_class='integrity' " <>
               "WHERE id=$1 AND settlement_run_id=$2 RETURNING id",
             [id, token]
           ) == [[id]], do: S.abort(tx, :settlement_run_changed)

    :ok
  end

  @doc "Authorize retry of the exact frozen digest or a parked settlement identity."
  @spec retry_verification(term(), binary(), binary(), {binary(), binary(), binary()}, term()) ::
          {:ok, :ok} | {:error, term()}
  def retry_verification(db, enc, id, authority, expected) do
    # The existing due timestamp is the exact postimage of this invocation.
    # Keep it only for this synchronous transaction/readback, never as authority
    # to repeat a mutation or to claim a later operator's retry.
    ref = make_ref()

    try do
      result =
        S.settlement(
          db,
          id,
          fn tx, s ->
            authorize_retry!(tx, s, enc, authority)
            postimage = retry_locked!(tx, s, expected, elem(authority, 1))
            Process.put(ref, postimage)
            :ok
          end,
          :update
        )

      case result do
        {:error, :commit_unknown} ->
          confirm_retried(db, enc, id, authority, Process.get(ref))

        outcome ->
          outcome
      end
    after
      Process.delete(ref)
    end
  end

  defp authorize_retry!(tx, s, enc, {actor, session, uuid})
       when is_binary(actor) and is_binary(session) and is_binary(uuid) do
    S.writable!(tx)
    S.authorize_browser!(tx, session, enc, actor, :clinician, :mutate, :share)

    unless s.encounter == enc and not failed_terminal?(tx, s.id) and
             S.rows(
               tx,
               "SELECT deployment_uuid::text FROM deployment_identity WHERE singleton AND revision=3 FOR SHARE",
               []
             ) == [[uuid]],
           do: S.abort(tx, :retry_denied)
  end

  defp authorize_retry!(tx, _s, _enc, _authority), do: S.abort(tx, :retry_denied)

  defp confirm_retried(db, enc, id, authority, {%DateTime{} = due, expected}) do
    result =
      S.settlement(
        db,
        id,
        fn tx, s ->
          unless retried_disposition?(tx, s, expected, due),
            do: S.abort(tx, :commit_unknown)

          authorize_retry!(tx, s, enc, authority)

          unless S.rows(
                   tx,
                   "SELECT id FROM browser_sessions WHERE id=$1 AND NOT revoked AND expires_at>clock_timestamp()",
                   [elem(authority, 1)]
                 ) == [[elem(authority, 1)]], do: S.abort(tx, :commit_unknown)

          :ok
        end,
        :update
      )

    case result do
      {:ok, :ok} = ok -> ok
      {:error, :durability_policy_violation} = error -> error
      _ -> {:error, :commit_unknown}
    end
  end

  defp confirm_retried(_db, _enc, _id, _authority, _postimage),
    do: {:error, :commit_unknown}

  defp retried_disposition?(tx, %{state: "finalizing"} = s, {:blocked, freeze_id, digest}, due) do
    not is_nil(s.frozen_at) and
      S.rows(
        tx,
        "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
        [s.id]
      ) ==
        [[freeze_id, digest]] and
      S.rows(
        tx,
        "SELECT id FROM acquisitions WHERE id=$1 AND state='finalizing' " <>
          "AND settlement_run_id IS NULL AND verification_attempts=0 AND blocked_reason IS NULL " <>
          "AND settlement_failures=0 AND settlement_failure_class IS NULL " <>
          "AND settlement_next_due_at=$2",
        [s.id, due]
      ) == [[s.id]]
  end

  defp retried_disposition?(tx, %{state: phase} = s, {:parked, phase, freeze}, due)
       when phase in ["settlement_pending", "finalizing"] do
    frozen =
      S.rows(
        tx,
        "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
        [s.id]
      )

    exact =
      case {phase, freeze, frozen, s.frozen_at} do
        {"settlement_pending", :no_frozen_input, [], nil} ->
          true

        {"finalizing", {freeze_id, digest}, [[freeze_id, digest]], at}
        when is_binary(freeze_id) and is_binary(digest) and not is_nil(at) ->
          true

        _ ->
          false
      end

    exact and
      S.rows(
        tx,
        "SELECT id FROM acquisitions WHERE id=$1 AND state=$2 " <>
          "AND settlement_run_id IS NULL AND settlement_failures=0 " <>
          "AND settlement_failure_class IS NULL AND settlement_next_due_at=$3",
        [s.id, phase, due]
      ) == [[s.id]]
  end

  defp retried_disposition?(_tx, _s, _expected, _due), do: false

  defp retry_locked!(tx, %{state: "verification_blocked"} = s, digest, session)
       when is_binary(digest) do
    freeze_id =
      case S.rows(
             tx,
             "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
             [s.id]
           ) do
        [[freeze_id, ^digest]] when not is_nil(s.frozen_at) -> freeze_id
        _ -> S.abort(tx, :retry_denied)
      end

    case S.rows(
           tx,
           "UPDATE acquisitions SET state='finalizing',verification_attempts=0,blocked_reason=NULL," <>
             "settlement_next_due_at=clock_timestamp(),settlement_failures=0,settlement_failure_class=NULL " <>
             "WHERE id=$1 AND state='verification_blocked' AND settlement_run_id IS NULL " <>
             "AND settlement_next_due_at IS NULL " <>
             "AND EXISTS(SELECT 1 FROM browser_sessions WHERE id=$2 AND NOT revoked AND expires_at>clock_timestamp()) " <>
             "RETURNING settlement_next_due_at",
           [s.id, session]
         ) do
      [[%DateTime{} = due]] -> {due, {:blocked, freeze_id, digest}}
      _ -> S.abort(tx, :retry_denied)
    end
  end

  defp retry_locked!(tx, %{state: phase} = s, {:parked, phase, freeze}, session)
       when phase in ["settlement_pending", "finalizing"] do
    frozen =
      S.rows(
        tx,
        "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
        [s.id]
      )

    exact =
      case {phase, freeze, frozen, s.frozen_at} do
        {"settlement_pending", :no_frozen_input, [], nil} ->
          true

        {"finalizing", {freeze_id, digest}, [[freeze_id, digest]], at}
        when is_binary(freeze_id) and is_binary(digest) and not is_nil(at) ->
          true

        _ ->
          false
      end

    unless exact, do: S.abort(tx, :retry_denied)

    case S.rows(
           tx,
           "UPDATE acquisitions SET settlement_failures=0,settlement_failure_class=NULL," <>
             "settlement_next_due_at=clock_timestamp() WHERE id=$1 AND state=$2 " <>
             "AND settlement_failure_class='operator_retry_required' " <>
             "AND settlement_run_id IS NULL AND settlement_next_due_at IS NULL " <>
             "AND EXISTS(SELECT 1 FROM browser_sessions WHERE id=$3 AND NOT revoked AND expires_at>clock_timestamp()) " <>
             "RETURNING settlement_next_due_at",
           [s.id, phase, session]
         ) do
      [[%DateTime{} = due]] -> {due, {:parked, phase, freeze}}
      _ -> S.abort(tx, :retry_denied)
    end
  end

  defp retry_locked!(tx, _s, _expected, _session), do: S.abort(tx, :retry_denied)

  @doc """
  The single compare-and-promote transaction. All bytes have been independently verified before
  entry.
  """
  def promote(db, id, proof, deadline) do
    # These immutable terms need no database lock. Keep their potentially
    # large canonical encodings outside the bounded control transaction.
    with :ok <- validate_promotion_digests(proof) do
      submit_promotion(db, id, proof, deadline)
    end
  end

  defp submit_promotion(db, id, proof, deadline) do
    case S.settlement(db, id, fn tx, s -> promote_locked(tx, s, id, proof, deadline) end) do
      {:error, :commit_unknown} -> confirm_promoted(db, id, proof)
      result -> result
    end
  end

  # Readback only: never submit another effect after an unknown commit.
  defp confirm_promoted(db, id, proof) do
    result =
      S.settlement(db, id, fn tx, s ->
        S.writable!(tx)
        assert_promotion_root!(tx, proof)

        unless s.state == "sealed" and exact_sealed_manifest?(tx, id, proof),
          do: S.abort(tx, :commit_unknown)

        proof.digest
      end)

    case result do
      {:ok, digest} -> {:ok, digest}
      {:error, :durability_policy_violation} = error -> error
      _ -> {:error, :commit_unknown}
    end
  end

  defp exact_sealed_manifest?(tx, id, proof) do
    sealed_candidate?(tx, id, proof.digest) and not failed_terminal?(tx, id) and
      S.rows(
        tx,
        "SELECT digest FROM acquisition_manifests WHERE acquisition_id=$1 " <>
          "AND freeze_id=$2 AND frozen_digest=$3 AND body=$4::jsonb",
        [id, proof.freeze_id, proof.frozen_digest, proof.manifest]
      ) == [[proof.digest]]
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

    assert_promotion_root!(tx, proof)

    unless S.rows(
             tx,
             "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
             [id]
           ) == [[proof.freeze_id, proof.frozen_digest]], do: S.abort(tx, :snapshot_changed)

    case S.rows(tx, "SELECT digest FROM acquisition_manifests WHERE acquisition_id=$1", [id]) do
      [[digest]] ->
        if digest == proof.digest and session.state == "sealed" and
             exact_sealed_manifest?(tx, id, proof),
           do: digest,
           else: S.abort(tx, :manifest_conflict)

      [] ->
        assert_run!(tx, id, proof.run_id)
        if failed_terminal?(tx, id), do: S.abort(tx, :failed_terminal)
        verification_deadline!(tx, deadline)
        promote_manifest!(tx, session, id, proof, deadline)
    end
  end

  defp assert_promotion_root!(tx, proof) do
    unless RootAuthority.check(proof.root_owner, proof.root, %{
             root: proof.root,
             token: proof.root_token
           }) == :ok,
           do: S.abort(tx, :root_ownership_lost)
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

    unless S.rows(
             tx,
             "UPDATE acquisitions SET state='sealed',blocked_reason=NULL,settlement_run_id=NULL,settlement_next_due_at=NULL,settlement_failure_class=NULL,settlement_failures=0 WHERE id=$1 AND " <>
               "state='finalizing' AND settlement_run_id=$2 RETURNING id",
             [id, proof.run_id]
           ) == [[id]], do: S.abort(tx, :settlement_run_changed)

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

  def block_acquisition(db, id, %{fence: fence, receipt: receipt, reason: reason}) do
    S.settlement(
      db,
      id,
      fn tx, s ->
        S.writable!(tx)

        unless S.rows(
                 tx,
                 "SELECT receipt FROM stream_attempts WHERE acquisition_id=$1 AND fence=$2 AND terminal_status='failed' AND attempt_state IN ('terminal_recorded','terminal')",
                 [id, fence]
               ) == [[receipt]],
               do: S.abort(tx, :failed_terminal_not_projected)

        [[run]] = S.rows(tx, "SELECT settlement_run_id FROM acquisitions WHERE id=$1", [id])

        cond do
          s.state == "sealed" ->
            S.abort(tx, :immutable_evidence)

          not is_nil(run) ->
            :settlement_owned

          true ->
            S.rows(
              tx,
              "UPDATE acquisitions SET state='integrity_blocked',blocked_reason=$2," <>
                "settlement_next_due_at=NULL,settlement_failure_class='integrity' WHERE id=$1 AND settlement_run_id IS NULL",
              [id, bounded_reason(reason)]
            )

            :blocked
        end
      end,
      :update
    )
  end

  # The same row-local predicate is used for the ordered scan and the locked recheck.
  @expiry_predicate "a.state='capturing' AND (s.authority_state<>'authorized' OR " <>
                      "s.expires_at<=clock_timestamp() OR s.maximum_at<=clock_timestamp() OR " <>
                      "e.closed_at IS NOT NULL OR (s.device_id IS NOT NULL AND EXISTS(SELECT 1 FROM " <>
                      "device_credentials c JOIN device_grants g USING(device_id) WHERE " <>
                      "c.device_id=s.device_id AND g.encounter_id=s.encounter_id AND " <>
                      "g.profile=s.profile AND (c.revoked OR g.revoked OR " <>
                      "g.expires_at<=clock_timestamp()))) OR (s.browser_session IS NOT NULL AND " <>
                      "EXISTS(SELECT 1 FROM browser_sessions b WHERE b.id=s.browser_session AND " <>
                      "(b.revoked OR b.expires_at<=clock_timestamp()))))"

  @expiry_from " FROM acquisition_sessions s JOIN acquisitions a USING(id) " <>
                 "JOIN encounters e ON e.id=s.encounter_id WHERE "

  def expiring(db) do
    for [id] <-
          S.rows(
            db,
            "SELECT s.id" <>
              @expiry_from <>
              @expiry_predicate <>
              " ORDER BY s.expires_at,s.id LIMIT 64",
            []
          ),
        do: id
  end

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
      S.write(
        db,
        fn tx ->
          S.rows(tx, "SELECT id FROM encounters WHERE id=$1 FOR UPDATE", [enc])
          S.writable!(tx)

          S.rows(
            tx,
            "UPDATE acquisitions SET " <>
              "state='integrity_blocked',blocked_reason='unadmitted_expiry'," <>
              "disposition='no_evidence' WHERE id=$1 AND state='reserved' AND NOT " <>
              "EXISTS(SELECT 1 FROM acquisition_sessions WHERE id=$1)",
            [id]
          )
        end
      )
    end)

    :ok
  end

  @doc "Close expired authority and enter settlement in one encounter-first SQL transaction."
  def expire(db, id, clock) do
    S.settlement(
      db,
      id,
      fn tx, s ->
        S.writable!(tx)

        if s.state == "capturing" and
             S.rows(tx, "SELECT s.id" <> @expiry_from <> @expiry_predicate <> " AND s.id=$1", [id]) ==
               [[id]] do
          S.rows(
            tx,
            "UPDATE acquisition_sessions SET authority_state='expired'," <>
              "generation=generation+1,connection_state='disconnected' WHERE id=$1 AND authority_state='authorized'",
            [id]
          )

          S.fact(tx, id, "clock_freeze", clock, :settlement)

          S.fact(
            tx,
            id,
            "interrupted",
            %{"reason" => "authority_ended", "trailing_loss" => "unknown"},
            :settlement
          )

          begin_settlement!(tx, s, expiry_inventory(tx, s, id), "interrupted")
        else
          :current
        end
      end,
      :update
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

  defp bounded_reason(reason),
    do: reason |> inspect(limit: 8, printable_limit: 180) |> String.slice(0, 256)
end
