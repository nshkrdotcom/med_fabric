defmodule MedFabric.Store.AcquisitionSessions.Attempts do
  @moduledoc false
  alias MedEx.{Closed, Receipt, Serialization}
  alias MedFabric.Store.AcquisitionSessions, as: S

  @max_attempts 33
  @snapshot_bytes 16_777_216
  @closure_bytes 65_536

  @doc "Reserve a stream under the write scope before locking its attempt history."
  def reserve_stream(db, bind, stream, digest) do
    S.status_scoped(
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
          _ -> S.abort(tx, :invalid_stream)
        end
      end,
      :update
    )
  end

  def reserve_attempt(tx, s, stream) do
    unless s.state == "capturing" and is_nil(s.frozen_at) and Map.has_key?(s.descriptors, stream),
      do: S.abort(tx, :inactive)

    attempts = attempts(tx, s.id, stream)
    if length(attempts) >= @max_attempts - 1, do: S.abort(tx, :closure_capacity_exhausted)

    if Enum.any?(attempts, &(&1.state in ["open", "unknown"])),
      do: S.abort(tx, :prior_effect_not_quiescent)

    case Enum.find(attempts, &(&1.generation == s.generation)) do
      nil ->
        insert_attempt!(tx, s, stream)

      %{state: state} = attempt when state in ["reserved", "terminal_recorded", "terminal"] ->
        attempt

      _ ->
        S.abort(tx, :readmission_required)
    end
  end

  defp insert_attempt!(tx, s, stream) do
    fence = S.nonce()
    number = if stream == "audio", do: 1, else: 2
    charge_attempt!(tx, s.id, :ordinary)

    S.rows(
      tx,
      "INSERT INTO stream_attempts(acquisition_id,stream,number,generation,fence) " <>
        "VALUES($1,$2,$3,$4,$5)",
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

  @doc """
  Reserve a fresh journal solely for terminal settlement after raw authority has ended. Frozen
  evidence identity does not change.
  """
  def reserve_settlement_attempt(tx, s, stream) do
    unless s.frozen_at == nil and s.state == "settlement_pending" and
             Map.has_key?(s.descriptors, stream),
           do: S.abort(tx, :settlement_not_authorized)

    previous = attempts(tx, s.id, stream)

    if Enum.any?(previous, &(&1.state in ["open", "unknown"])),
      do: S.abort(tx, :prior_effect_not_quiescent)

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
    if length(previous) >= @max_attempts, do: S.abort(tx, :closure_capacity_exhausted)

    generation =
      if Enum.any?(previous, &(&1.generation == s.generation)) do
        [[generation]] =
          S.rows(
            tx,
            "UPDATE acquisition_sessions SET generation=generation+1 WHERE id=$1 RETURNING " <>
              "generation",
            [s.id]
          )

        generation
      else
        s.generation
      end

    charge_attempt!(tx, s.id, :settlement)
    fence = S.nonce()
    number = if stream == "audio", do: 1, else: 2

    S.rows(
      tx,
      "INSERT INTO stream_attempts(acquisition_id,stream,number,generation,fence) " <>
        "VALUES($1,$2,$3,$4,$5)",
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
          S.rows(
            tx,
            "SELECT " <>
              "fence,generation,number,attempt_state,receipt,sealed_index,index_digest," <>
              "terminal_status,terminal_reason FROM stream_attempts WHERE acquisition_id=$1 " <>
              "AND stream=$2 ORDER BY generation DESC FOR UPDATE",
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
    unless match?({:ok, _}, Receipt.parse(receipt)) and receipt.fence == fence,
      do: S.abort(tx, :invalid_receipt)

    # Discover the immutable parent without a row lock, then take acquisition,
    # session and attempt locks in exactly the same order as settlement.
    id =
      case S.rows(tx, "SELECT acquisition_id FROM stream_attempts WHERE fence=$1", [fence]) do
        [[id]] -> id
        _ -> S.abort(tx, :unknown_attempt)
      end

    S.evidence_phase!(tx, id, :settlement)

    case S.rows(
           tx,
           "SELECT receipt,attempt_state FROM stream_attempts WHERE acquisition_id=$1 AND " <>
             "fence=$2 FOR UPDATE",
           [id, fence]
         ) do
      [[known, state]] ->
        verify_known_receipt!(tx, known, receipt)
        store_receipt!(tx, fence, known, state, receipt, closed)
        receipt

      _ ->
        S.abort(tx, :unknown_attempt)
    end
  end

  defp store_receipt!(tx, fence, known, state, receipt, closed)
       when state in ["terminal_recorded", "terminal"] do
    unless known == Receipt.to_map(receipt), do: S.abort(tx, :terminal_receipt_immutable)
    verify_terminal_receipt!(tx, fence, closed)
  end

  defp store_receipt!(tx, fence, _known, _state, receipt, closed),
    do: persist_receipt!(tx, fence, receipt, closed)

  defp verify_terminal_receipt!(_tx, _fence, nil), do: :ok

  defp verify_terminal_receipt!(tx, fence, closed) do
    unless S.rows(
             tx,
             "SELECT terminal_status,terminal_reason FROM stream_attempts WHERE fence=$1",
             [fence]
           ) ==
             [[to_string(closed.status), closed.reason]],
           do: S.abort(tx, :terminal_conflict)
  end

  defp verify_known_receipt!(_tx, nil, _receipt), do: :ok

  defp verify_known_receipt!(tx, known, receipt) do
    with {:ok, old} <- Receipt.parse(known), :ok <- Receipt.observe(old, receipt) do
      :ok
    else
      _ -> S.abort(tx, :receipt_conflict)
    end
  end

  defp persist_receipt!(tx, fence, receipt, nil),
    do:
      S.rows(
        tx,
        "UPDATE stream_attempts SET receipt=$2,attempt_state='open' WHERE fence=$1 AND " <>
          "receipt " <>
          "IS DISTINCT FROM $2",
        [fence, Receipt.to_map(receipt)]
      )

  defp persist_receipt!(tx, fence, receipt, %Closed{
         receipt: receipt,
         status: status,
         reason: reason
       }),
       do:
         S.rows(
           tx,
           "UPDATE stream_attempts SET " <>
             "receipt=$2,attempt_state='terminal_recorded',terminal_status=$3," <>
             "terminal_reason=$4 WHERE fence=$1",
           [fence, Receipt.to_map(receipt), to_string(status), reason]
         )

  def mark_attempt(tx, fence, state) when state in ["quiescent", "unknown"] do
    [[id]] = S.rows(tx, "SELECT acquisition_id FROM stream_attempts WHERE fence=$1", [fence])
    S.evidence_phase!(tx, id, :settlement)

    S.rows(
      tx,
      "UPDATE stream_attempts SET attempt_state=$2 WHERE fence=$1 AND attempt_state NOT IN " <>
        "('terminal_recorded','terminal')",
      [fence, state]
    )
  end

  defp charge_attempt!(tx, id, mode) do
    S.evidence_phase!(tx, id, mode)
    limit = if mode == :settlement, do: @snapshot_bytes, else: @snapshot_bytes - @closure_bytes
    # Maximum canonical nine-field receipt, fence/generation/state/disposition and
    # timestamp wrappers. This is reserved once, never per waveform frame.
    unless S.rows(
             tx,
             "UPDATE acquisitions SET evidence_bytes=evidence_bytes+2048 WHERE id=$1 AND " <>
               "evidence_bytes+2048<=$2 RETURNING id",
             [id, limit]
           ) == [[id]], do: S.abort(tx, :evidence_capacity)
  end
end
