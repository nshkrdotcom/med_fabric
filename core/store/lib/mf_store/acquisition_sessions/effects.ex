defmodule MedFabric.Store.AcquisitionSessions.Effects do
  @moduledoc false
  alias MedEx.{Closed, ContractRules, Receipt, Serialization}
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.AcquisitionSessions.Authority
  alias MedFabric.Store.AcquisitionSessions.Policy

  @doc "One bounded local open deadline, measured before authority checkout."
  def open_deadline(db, bind, budget \\ 30_000) do
    started = System.monotonic_time(:millisecond)

    S.status_scoped(db, bind, fn tx, s ->
      remaining =
        if s.state == "capturing",
          do: S.authority_ms(tx, s.id),
          else: Authority.disclosure_ms(tx, s.id)

      cutoff = min(started + remaining, started + budget)
      if System.monotonic_time(:millisecond) >= cutoff, do: S.abort(tx, :admission_expired)
      cutoff
    end)
  end

  @doc "Authorize an exact immutable operation; this transaction ends before submission."
  def authorize_effect(db, bind, fence, operation, prior, cutoff) do
    started = System.monotonic_time(:millisecond)

    S.scoped(db, bind, fn tx, s ->
      unless(Policy.capturing?(s), do: S.abort(tx, :frozen_evidence))
      unless s.boot == bind.boot, do: S.abort(tx, :stale_binding)
      admit_by = min(cutoff, min(started + s.authority_ms, started + 2_000))
      authorize_attempt!(tx, s, bind.connection, fence, operation, prior, admit_by)
    end)
  end

  @doc "Authorize terminal settlement without renewing expired source authority."
  def authorize_settlement(db, id, fence, operation, prior, cutoff) do
    started = System.monotonic_time(:millisecond)

    S.settlement(db, id, fn tx, s ->
      unless s.state == "settlement_pending" and is_nil(s.frozen_at),
        do: S.abort(tx, :settlement_not_authorized)

      authorize_attempt!(tx, s, nil, fence, operation, prior, min(cutoff, started + 2_000))
    end)
  end

  defp authorize_attempt!(tx, s, connection, fence, operation, prior, admit_by) do
    if System.monotonic_time(:millisecond) >= admit_by, do: S.abort(tx, :admission_expired)
    expected_state = if operation == :open, do: "reserved", else: "open"

    case S.rows(
           tx,
           "SELECT stream,attempt_state,receipt,generation FROM stream_attempts WHERE " <>
             "acquisition_id=$1 AND fence=$2 FOR UPDATE",
           [s.id, fence]
         ) do
      [[stream, ^expected_state, known, generation]] ->
        unless same_receipt?(known, prior) and Map.has_key?(s.descriptors, stream) and
                 generation == s.generation and valid_effect?(operation),
               do: S.abort(tx, :effect_identity_changed)

        # Admission already validated the canonical descriptor, and SQL makes it immutable.
        with %{"descriptor_ref" => descriptor_ref, "source_epoch" => epoch} <-
               s.descriptors[stream],
             true <- ContractRules.digest?(descriptor_ref),
             {:ok, source_epoch} <- Serialization.parse_uint64(epoch) do
          %{
            id: s.id,
            stream: stream,
            fence: fence,
            operation: operation,
            descriptor_ref: descriptor_ref,
            source_epoch: source_epoch,
            expected_receipt: known,
            generation: generation,
            connection: connection,
            admit_by: admit_by,
            owner: self(),
            token: make_ref(),
            sequence: System.unique_integer([:positive, :monotonic])
          }
        else
          _ -> S.abort(tx, :effect_identity_changed)
        end

      _ ->
        S.abort(tx, :effect_not_authorized)
    end
  end

  defp valid_effect?(operation) when operation in [:open, :checkpoint, :fail_conflict], do: true
  defp valid_effect?({:finish, reason}), do: is_nil(reason) or is_binary(reason)
  defp valid_effect?(_), do: false

  defp same_receipt?(nil, nil), do: true
  defp same_receipt?(known, %Receipt{} = prior), do: known == Receipt.to_map(prior)
  defp same_receipt?(known, prior), do: known == prior

  @doc "Project conclusive durable evidence after physical barriers under canonical locks."
  def project_effect(db, authorization, %Receipt{} = receipt, closed \\ nil) do
    if authorization.owner == self() do
      S.settlement(db, authorization.id, fn tx, _ ->
        S.evidence_phase!(tx, authorization.id, :settlement)
        project_locked(tx, authorization, receipt, closed)
      end)
    else
      {:error, :effect_owner_required}
    end
  end

  defp project_locked(tx, authorization, receipt, closed) do
    case S.rows(
           tx,
           "SELECT receipt,attempt_state,generation,stream FROM stream_attempts WHERE " <>
             "acquisition_id=$1 AND fence=$2 FOR UPDATE",
           [authorization.id, authorization.fence]
         ) do
      [[known, state, generation, stream]] ->
        unless generation == authorization.generation and stream == authorization.stream and
                 valid_projection?(authorization, receipt, closed) and
                 (known == authorization.expected_receipt or known == Receipt.to_map(receipt)) and
                 state in ["reserved", "open", "terminal_recorded", "terminal"],
               do: S.abort(tx, :effect_projection_conflict)

        S.record_receipt(tx, authorization.fence, receipt, closed)

      _ ->
        S.abort(tx, :unknown_attempt)
    end
  end

  defp valid_projection?(authorization, receipt, closed) do
    expected = %{
      stream_id: authorization.stream,
      source_epoch: authorization.source_epoch,
      descriptor_ref: authorization.descriptor_ref,
      fence: authorization.fence
    }

    Receipt.validate_identity(receipt, expected) == :ok and
      allowed_progress?(authorization.expected_receipt, receipt) and
      operation_result?(authorization.operation, receipt, closed)
  end

  defp allowed_progress?(nil, receipt), do: receipt.journal_generation == 1

  defp allowed_progress?(known, receipt) do
    with {:ok, previous} <- Receipt.parse(known),
         :ok <- Receipt.observe(previous, receipt) do
      receipt.journal_generation in [previous.journal_generation, previous.journal_generation + 1]
    else
      _ -> false
    end
  end

  defp operation_result?(operation, _receipt, nil) when operation in [:open, :checkpoint],
    do: true

  defp operation_result?({:finish, nil}, receipt, %Closed{receipt: receipt, status: :finished}),
    do: true

  defp operation_result?({:finish, reason}, receipt, %Closed{
         receipt: receipt,
         status: :interrupted,
         reason: reason
       }),
       do: is_binary(reason)

  defp operation_result?(:fail_conflict, receipt, %Closed{receipt: receipt, status: :failed}),
    do: true

  defp operation_result?(_, _, _), do: false
end
