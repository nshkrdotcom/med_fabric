defmodule MedFabric.Exam.AcquisitionManifest do
  @moduledoc "One immutable frozen input, independent bounded verification, and one content-addressed promotion."
  alias MedEx.{CanonicalJSON, Closed, Receipt, Serialization, StreamWriter}
  alias MedEx.Storage.File, as: Storage
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Domain.DeviceMeasurement

  alias MedFabric.Exam.{
    AcquisitionIngress,
    ClockObservations,
    Context,
    DeviceRootLock,
    LogPrivacy
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.Postgres
  @manifest_bytes 67_108_864
  @index_bytes 16_777_216
  @verification_ms 300_000

  def root(context, id),
    do: Path.join([context.artifact_dir, "acquisitions-v4", Serialization.sha256(id)])

  def attempt_dir(context, id, name, fence) when name in ["audio", "ecg"] do
    if S.identifier?(fence),
      do: Path.join([root(context, id), name, fence]),
      else: raise(ArgumentError, "invalid attempt fence")
  end

  def attempt_dir(_, _, _, _), do: raise(ArgumentError, "invalid stream namespace")

  def manifest_path(context, id, digest),
    do: Path.join(root(context, id), digest <> ".manifest.mej1")

  def inventory_digest(entries),
    do:
      Serialization.digest(for row <- entries, do: [row["event"]["event_id"], row["fingerprint"]])

  def finish(context, bind, final) do
    with {:ok, status} <- S.completed(context.db, bind, final) do
      case status.phase do
        "capturing" ->
          begin_finalization(context, bind, final)

        _ ->
          # Polling observes DB state. The scanner owns unique work admission.
          {:ok, status}
      end
    end
  end

  defp begin_finalization(context, bind, final) do
    S.accept_final(context.db, bind, final, ClockObservations.wall_mapping())
  end

  @doc "Executed only by an admitted root worker with its original absolute deadline."
  def run(context, id, run_id, deadline) do
    with :ok <- before_deadline(deadline),
         :ok <- confirm_armed_run(context, id, run_id),
         :ok <- DeviceRootLock.verification_slot(context.root_owner, id, deadline) do
      finish_verification_slot(context, id, run_admitted(context, id, run_id, deadline))
    else
      {:error, _} = error -> {:not_started, error}
    end
  rescue
    error ->
      LogPrivacy.failure("manifest_verification", error, __STACKTRACE__)
      {:unproved, {:error, :verification_failed}}
  catch
    :exit, reason ->
      LogPrivacy.failure("manifest_verification", reason, __STACKTRACE__)
      {:unproved, {:error, :verification_unknown}}
  end

  # This transaction asserts the durable token and has no application writes.
  # An unavailable or rolled-back readback cannot admit physical work; it can
  # retire as a capacity refusal. Token mismatch and policy violations remain
  # unclassified, and therefore cannot clear a different run.
  defp confirm_armed_run(context, id, run_id) do
    case S.confirm_settlement_work(Context.effects(context), id, run_id) do
      {:ok, ^run_id} ->
        :ok

      {:error, {:not_submitted, :unavailable}} ->
        {:error, :settlement_reservation_unconfirmed}

      {:error, {:rollback, kind, _}} when kind in [:contention, :cancelled] ->
        {:error, :settlement_reservation_unconfirmed}

      {:error, :commit_unknown} ->
        {:error, :settlement_reservation_unconfirmed}

      error ->
        error
    end
  end

  defp finish_verification_slot(_context, _id, {:unproved, _} = failure), do: failure

  defp finish_verification_slot(context, id, result) do
    case DeviceRootLock.verification_done(context.root_owner, id) do
      :ok -> {:retired, result}
      _ -> {:unproved, {:error, :verification_cleanup_unknown}}
    end
  catch
    :exit, {:timeout, _} ->
      # Only the monitored scheduler can resolve this result after DOWN and
      # an independent exact root retirement readback; no caller may finish it
      # on this message alone.
      retry_slot_finish(context, id, result)
  end

  defp retry_slot_finish(context, id, result) do
    case DeviceRootLock.verification_done(context.root_owner, id) do
      :ok -> {:retired, result}
      {:error, :verification_owner_required} -> {:retirement_unconfirmed, result}
      _ -> {:unproved, {:error, :verification_cleanup_unknown}}
    end
  catch
    :exit, {:timeout, _} -> {:retirement_unconfirmed, result}
  end

  defp run_admitted(context, id, run_id, deadline) do
    with :ok <- before_deadline(deadline),
         {:ok, s} <- S.settlement(Context.effects(context), id, fn _, s -> s end),
         :ok <- AcquisitionIngress.quiesce(context, id, Map.keys(s.descriptors), deadline),
         :ok <- DeviceRootLock.source_quiescent(context.root_owner, id),
         :ok <- before_deadline(deadline) do
      gated(context, id, Map.keys(s.descriptors), deadline, fn ->
        verify_and_promote(context, id, run_id, s.state, deadline)
      end)
    else
      error -> physical_outcome(error)
    end
  end

  defp verify_and_promote(context, id, run_id, phase, deadline) do
    with :ok <- prepare_freeze(context, id, run_id, phase, deadline),
         :ok <- before_deadline(deadline),
         {:ok, frozen} when is_map(frozen) <-
           S.begin_verification(Context.effects(context), id, run_id, deadline),
         {:ok, verified} <- verify_inputs(context, frozen, :install, deadline),
         :ok <- before_deadline(deadline),
         {:ok, built} <- build(verified),
         :ok <- before_deadline(deadline),
         :ok <- install(context, id, built.bytes, built.digest, deadline),
         {:ok, %{root: root, token: token}} <-
           RootAuthority.request(context.root_owner, root(context, id)),
         proof = %{
           root_owner: context.root_owner,
           run_id: run_id,
           root: root,
           root_token: token,
           freeze_id: frozen.freeze_id,
           frozen_digest: frozen.digest,
           outputs: verified.outputs,
           expected_receipts: verified.expected_receipts,
           digest: built.digest,
           manifest: built.manifest
         },
         :ok <- before_deadline(deadline),
         {:ok, digest} <- promote_candidate(context, id, proof, deadline) do
      {:ok, digest}
    else
      {:ok, :blocked} ->
        {:error, :verification_retry_exhausted}

      {:error, reason}
      when reason in [
             :root_ownership_lost,
             :root_owner_unavailable,
             :root_owner_required,
             :untrusted_root
           ] ->
        {:unproved, {:error, :verification_unknown}}

      outcome ->
        outcome
    end
  end

  defp promote_candidate(context, id, proof, deadline) do
    case S.promote(Context.effects(context), id, proof, deadline) do
      {:error, :commit_unknown} -> {:error, {:promotion_unknown, proof.digest}}
      result -> result
    end
  end

  defp prepare_freeze(_context, _id, _run_id, "finalizing", deadline),
    do: before_deadline(deadline)

  defp prepare_freeze(context, id, run_id, "settlement_pending", deadline) do
    with :ok <- before_deadline(deadline),
         {:ok, s} <-
           S.settlement(Context.effects(context), id, fn tx, s ->
             %{
               session: s,
               streams:
                 Map.new(s.descriptors, fn {name, descriptor} ->
                   {name,
                    %{
                      descriptor: descriptor,
                      generation: s.generation,
                      attempts: S.attempts(tx, id, name)
                    }}
                 end)
             }
           end),
         :ok <- settle_streams(context, id, s, deadline),
         :ok <- before_deadline(deadline),
         {:ok, _} <- freeze_settlement(context, id, run_id, deadline) do
      :ok
    end
  end

  defp prepare_freeze(_, _, _, _, _), do: {:error, :finalization_not_pending}

  defp freeze_settlement(context, id, run_id, deadline) do
    case S.freeze_settlement(Context.effects(context), id, run_id, deadline) do
      {:error, :commit_unknown} -> {:error, :freeze_commit_unknown}
      result -> result
    end
  end

  defp settle_streams(context, id, inputs, deadline) do
    Enum.reduce_while(Enum.sort(inputs.streams), :ok, fn {name, stream}, :ok ->
      latest = Enum.find(stream.attempts, &(!is_nil(&1.receipt)))

      result =
        with :ok <- before_deadline(deadline),
             do: settle_stream(context, id, name, stream, latest, deadline)

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  defp settle_stream(_, _, _, _, %{state: "terminal_recorded", terminal_status: status}, _)
       when status in ["finished", "interrupted"], do: :ok

  defp settle_stream(_, _, _, _, %{state: "terminal_recorded", terminal_status: "failed"}, _),
    do: {:error, :failed_terminal}

  defp settle_stream(context, id, name, stream, _latest, deadline) do
    with {:ok, spec} <- Serialization.stream_spec(stream.descriptor),
         {:ok, reusable, history} <- unused_reservation(context, id, name, spec, stream, deadline),
         {:ok, prefix} <-
           physical_outcome(
             AcquisitionIngress.recover_previous(context, id, name, spec, history, deadline)
           ) do
      settle_prefix(context, id, name, spec, prefix, reusable, deadline)
    end
  end

  # Only an unused newest reservation of this generation can survive playback
  # contention. Absence is established under the SDK lock and our stream gate.
  defp unused_reservation(context, id, name, spec, stream, deadline) do
    case stream.attempts do
      [
        %{
          state: "reserved",
          generation: generation,
          receipt: nil,
          index: nil,
          digest: nil,
          terminal_status: nil,
          terminal_reason: nil
        } = row
        | rest
      ]
      when generation == stream.generation ->
        dir = attempt_dir(context, id, name, row.fence)

        if File.lstat(dir) == {:error, :enoent},
          do: verify_unused_attempt(context, id, name, spec, row, rest, dir, deadline),
          else: {:ok, nil, stream.attempts}

      _ ->
        {:ok, nil, stream.attempts}
    end
  end

  defp verify_unused_attempt(context, id, name, spec, row, rest, dir, deadline) do
    with :ok <- before_deadline(deadline),
         {:error, :enoent} <-
           Storage.recover(dir,
             stream: spec,
             fence: row.fence,
             root_owner: context.root_owner,
             timeout: remaining(deadline, 30_000)
           ),
         {:error, :enoent} <- File.lstat(dir),
         :ok <- DeviceRootLock.unpublished_quiescent(context.root_owner, {id, name}, row.fence) do
      {:ok, row.fence, rest}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :verification_unknown}
    end
  end

  defp settle_prefix(context, id, _name, _spec, nil, reusable, deadline),
    do: finish_unused(context, id, reusable, deadline)

  defp settle_prefix(_, _, _, _, %{terminal_recorded: true, index: %{terminal: :failed}}, _, _),
    do: {:error, :failed_terminal}

  defp settle_prefix(context, id, _name, _spec, %{terminal_recorded: true}, reusable, deadline),
    do: finish_unused(context, id, reusable, deadline)

  defp settle_prefix(
         context,
         id,
         _name,
         _spec,
         %{receipt: %{durable_sequence: 0, durable_sample: 0}},
         reusable,
         deadline
       ),
       do: finish_unused(context, id, reusable, deadline)

  defp settle_prefix(context, id, name, spec, prefix, reusable, deadline),
    do: interrupt_successor(context, id, name, spec, prefix, reusable, deadline)

  defp finish_unused(_, _, nil, _), do: :ok

  defp finish_unused(context, id, fence, deadline) do
    with :ok <- before_deadline(deadline),
         {:ok, _} <-
           S.settlement(Context.effects(context), id, fn tx, _ ->
             deadline!(tx, deadline)
             S.mark_attempt(tx, fence, "quiescent")
           end),
         do: :ok
  end

  defp interrupt_successor(context, id, name, spec, prefix, reusable, deadline) do
    with :ok <- before_deadline(deadline),
         {:ok, {kind, attempt}} <- reserve_settlement(context, id, name, deadline),
         :ok <- reservation_matches(kind, attempt.fence, reusable),
         :ok <- before_deadline(deadline),
         :ok <-
           DeviceRootLock.reserve_attempt(
             context.root_owner,
             id,
             attempt.fence,
             536_870_912,
             120_000,
             {:settlement, name},
             deadline
           ) do
      # From this boundary any exit/timeout may have admitted a physical owner.
      settle_reserved(context, id, name, spec, prefix, attempt, deadline)
    end
  end

  defp reserve_settlement(context, id, name, deadline) do
    case S.settlement(Context.effects(context), id, fn tx, s ->
           deadline!(tx, deadline)
           S.reserve_settlement_attempt(tx, s, name)
         end) do
      {:error, {:rollback, _, _}} -> {:error, :settlement_reservation_unconfirmed}
      {:error, {:not_submitted, _}} -> {:error, :settlement_reservation_unconfirmed}
      {:error, :commit_unknown} -> {:error, :settlement_reservation_unconfirmed}
      result -> result
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, :settlement_reservation_unconfirmed}
  catch
    :exit, _ -> {:error, :settlement_reservation_unconfirmed}
  end

  defp reservation_matches(:new, _, _), do: :ok
  defp reservation_matches(:reused, fence, fence) when is_binary(fence), do: :ok
  defp reservation_matches(_, _, _), do: {:error, :settlement_snapshot_changed}

  defp settle_reserved(context, id, name, spec, prefix, attempt, deadline) do
    dir = attempt_dir(context, id, name, attempt.fence)

    opts = [
      owner: self(),
      stream: spec,
      fence: attempt.fence,
      artifact_dir: dir,
      root_owner: context.root_owner,
      limits: S.writer_limits(spec),
      predecessor: prefix,
      terminal_only: true
    ]

    result =
      with :ok <- before_deadline(deadline),
           {:ok, prepared} <-
             prepare_successor(dir, Keyword.put(opts, :admit_by, deadline), {id, name}),
           :ok <- before_deadline(deadline) do
        settlement_terminal(
          context,
          id,
          attempt,
          Keyword.put(opts, :predecessor, prepared),
          deadline
        )
      end

    case result do
      {:unproved, _} = failure ->
        failure

      result ->
        outcome =
          if match?({:retired_effect, _, _}, result),
            do: :retired_unknown,
            else: :completed

        case DeviceRootLock.attempt_quiescent(context.root_owner, attempt.fence, outcome) do
          :ok -> result
          _ -> {:unproved, {:error, :verification_cleanup_unknown}}
        end
    end
  end

  defp prepare_successor(dir, opts, key) do
    case Storage.prepare_successor(dir, opts) do
      {:ok, _} = success ->
        success

      {:error, :admission_expired} = refusal ->
        refusal

      {:error, {:retired_unknown, reason}} = error
      when reason in [
             :root_ownership_lost,
             :root_owner_unavailable,
             :root_owner_required,
             :untrusted_root
           ] ->
        {:unproved, error}

      {:error, {:retired_unknown, reason}} ->
        {:retired_effect, key, {:error, {:retired_unknown, reason}}}

      error ->
        {:unproved, error}
    end
  end

  defp settlement_terminal(context, id, attempt, opts, deadline) do
    db = Context.effects(context)
    key = {id, opts[:stream].stream_id}

    with :ok <- before_deadline(deadline),
         {:ok, authorization} <-
           S.authorize_settlement(db, id, attempt.fence, :open, nil, deadline),
         :ok <- Postgres.effect_probe(db, authorization.admit_by),
         :ok <- DeviceRootLock.admit_effect(context.root_owner, key, authorization),
         {:ok, writer} <-
           open_settlement_writer(
             opts ++
               [
                 admit_by: authorization.admit_by,
                 wait_until: min(deadline, System.monotonic_time(:millisecond) + 30_000)
               ]
           ) do
      result =
        with {:ok, initial} <-
               StreamWriter.receipt(writer, attempt.fence, remaining(deadline, 30_000)),
             :ok <- project_settlement_effect(db, authorization, initial, nil),
             {:ok, terminal_authorization} <-
               S.authorize_settlement(
                 db,
                 id,
                 attempt.fence,
                 {:finish, "authority_ended; trailing_loss_unknown"},
                 initial,
                 deadline
               ),
             :ok <- Postgres.effect_probe(db, terminal_authorization.admit_by),
             :ok <- DeviceRootLock.admit_effect(context.root_owner, key, terminal_authorization),
             {:ok, %Closed{} = closed} <-
               StreamWriter.interrupt(
                 writer,
                 attempt.fence,
                 "authority_ended; trailing_loss_unknown",
                 %{
                   admit_by: terminal_authorization.admit_by,
                   wait_until: min(deadline, System.monotonic_time(:millisecond) + 30_000)
                 }
               ) do
          project_settlement_effect(db, terminal_authorization, closed.receipt, closed)
        end

      case StreamWriter.retire(writer, attempt.fence, 30_000) do
        :ok ->
          physical_outcome(result, key)

        {:error, :chunk_changed} ->
          {:retired_effect, key, {:error, {:retired_unknown, :chunk_changed}}}

        {:error, {:retired_unknown, _}} = error ->
          {:retired_effect, key, error}

        error ->
          {:unproved, error}
      end
    end
  end

  defp project_settlement_effect(db, authorization, receipt, closed) do
    case S.project_effect(db, authorization, receipt, closed) do
      {:ok, _} ->
        :ok

      {:error, {:not_submitted, :unavailable}} = error ->
        {:retired_effect, {authorization.id, authorization.stream}, error}

      {:error, :commit_unknown} ->
        {:retired_effect, {authorization.id, authorization.stream},
         {:error, {:projection_unknown, :commit_unknown}}}

      error ->
        {:unproved, error}
    end
  end

  defp open_settlement_writer(opts) do
    case StreamWriter.start_link(opts) do
      {:ok, _} = success -> success
      {:error, {:not_committed, _}} = refusal -> refusal
      error -> {:unproved, error}
    end
  end

  # The SDK distinguishes ambiguous effects from checked pre-effect and read
  # failures. Projection uncertainty carries its exact stream until checked
  # writer and gate retirement; the reservation stays charged until recovery.
  defp physical_outcome({:error, {:unknown, reason}} = error, _key)
       when reason in [:root_ownership_lost, :root_owner_unavailable, :root_scope_unavailable],
       do: {:unproved, error}

  defp physical_outcome({:error, {:unknown, reason}}, key),
    do: {:retired_effect, key, {:error, {:retired_unknown, reason}}}

  defp physical_outcome(result, _key), do: physical_outcome(result)

  defp physical_outcome({:error, {:unknown, _}} = error), do: {:unproved, error}
  defp physical_outcome({:error, :commit_unknown} = error), do: {:unproved, error}
  defp physical_outcome(result), do: result

  def verify_inputs(context, %{value: value} = frozen, operation, deadline) do
    id = value["session"]["id"]

    result =
      Enum.reduce_while(Enum.sort(value["streams"]), {:ok, %{}, %{}}, fn {name, stream},
                                                                         {:ok, entries, outputs} ->
        verification = {context, id, deadline, operation, value}

        case before_deadline(deadline) do
          :ok -> verify_frozen_stream(verification, name, stream, entries, outputs)
          error -> {:halt, error}
        end
      end)

    with :ok <- before_deadline(deadline),
         {:ok, streams, outputs} <- result,
         true <-
           Enum.all?(value["inventory"], fn row ->
             DeviceMeasurement.validate(row["event"]) == :ok and
               Serialization.digest(row["event"]) == row["fingerprint"]
           end),
         :ok <- inventory_matches(value["session"], value["inventory"]) do
      expected =
        Map.new(value["streams"], fn {name, stream} ->
          latest = Enum.find(stream["attempts"], &(!is_nil(&1["receipt"])))

          {name,
           if(is_nil(latest),
             do: :absent,
             else:
               {latest["fence"], latest["receipt"], latest["state"], latest["terminal_status"],
                latest["terminal_reason"]}
           )}
        end)

      {:ok, %{frozen: frozen, streams: streams, outputs: outputs, expected_receipts: expected}}
    else
      false -> {:error, :unverified_inventory}
      error -> error
    end
  end

  defp verify_frozen_stream(
         {context, id, deadline, operation, value},
         name,
         stream,
         entries,
         outputs
       ) do
    latest = Enum.find(stream["attempts"], &(!is_nil(&1["receipt"])))

    if no_stream_evidence?(latest) do
      verify_empty_stream(value["disposition"], name, entries, outputs)
    else
      verification = {context, id, deadline, operation, value["facts"]}
      verify_recorded_stream(verification, name, stream, latest, entries, outputs)
    end
  end

  defp no_stream_evidence?(nil), do: true

  defp no_stream_evidence?(attempt) do
    attempt["receipt"]["durable_sequence"] == "0" and
      attempt["receipt"]["durable_sample"] == "0" and attempt["state"] == "quiescent"
  end

  defp verify_empty_stream("interrupted", name, entries, outputs),
    do: {:cont, {:ok, Map.put(entries, name, %{"state" => "no_evidence"}), outputs}}

  defp verify_empty_stream(_, _, _, _), do: {:halt, {:error, :unverified_stream}}

  defp verify_recorded_stream(
         {context, id, deadline, operation, facts},
         name,
         stream,
         latest,
         entries,
         outputs
       ) do
    with "terminal_recorded" <- latest["state"],
         {:ok, spec} <- Serialization.stream_spec(stream["descriptor"]),
         {:ok, known} <- Receipt.parse(latest["receipt"]),
         remaining = deadline - System.monotonic_time(:millisecond),
         :ok <- before_deadline(deadline),
         {:ok, {terminal_index, index_digest}} <-
           verified_terminal_index(operation, attempt_dir(context, id, name, latest["fence"]),
             stream: spec,
             fence: latest["fence"],
             known_receipt: known,
             root_owner: context.root_owner,
             timeout: remaining
           ),
         true <-
           to_string(terminal_index.terminal) == latest["terminal_status"] and
             terminal_index.terminal_reason == latest["terminal_reason"],
         index = Serialization.to_map(terminal_index),
         :ok <-
           if(byte_size(CanonicalJSON.encode(index)) <= @index_bytes,
             do: :ok,
             else: index_capacity(operation)
           ) do
      entry = %{
        "digest" => index_digest,
        "index" => index,
        "clock" => ClockObservations.freeze(name, spec, facts)
      }

      output = %{
        fence: latest["fence"],
        receipt: latest["receipt"],
        index: index,
        digest: index_digest
      }

      {:cont, {:ok, Map.put(entries, name, entry), Map.put(outputs, name, output)}}
    else
      {:unproved, _} = failure -> {:halt, failure}
      {:error, _} = error -> {:halt, error}
      _ -> {:halt, {:error, :unverified_stream}}
    end
  end

  defp index_capacity(:read), do: {:error, {:read_failed, :index_capacity}}
  defp index_capacity({:layout, _}), do: index_capacity(:read)
  defp index_capacity(:install), do: {:error, :manifest_capacity}

  defp verify_terminal(:install, dir, opts),
    do: physical_outcome(Storage.reconcile_terminal(dir, opts))

  defp verify_terminal(:read, dir, opts), do: Storage.recover(dir, opts)

  defp verified_terminal_index({:layout, proofs}, dir, opts) do
    with {%MedEx.Storage.VerifiedIndex{artifact_dir: ^dir} = proof, receipt} <-
           Map.get(proofs, opts[:stream].stream_id),
         true <- proof.index.stream == opts[:stream] and proof.index.fence == opts[:fence],
         true <- Receipt.exact_prefix?(opts[:known_receipt], receipt) do
      {:ok, {proof.index, proof.index_digest}}
    else
      _ -> {:error, :unverified_stream}
    end
  end

  defp verified_terminal_index(operation, dir, opts) do
    with {:ok, prefix} <- verify_terminal(operation, dir, opts),
         true <- prefix.sealed and Receipt.exact_prefix?(opts[:known_receipt], prefix.receipt) do
      {:ok, {prefix.index, prefix.index_digest}}
    else
      false -> {:error, :unverified_stream}
      error -> error
    end
  end

  defp layout_covers_inputs?({:layout, proofs}, value) do
    MapSet.new(Map.keys(proofs)) == MapSet.new(Map.keys(value["streams"])) and
      Enum.all?(value["streams"], fn {_, stream} ->
        not no_stream_evidence?(Enum.find(stream["attempts"], &(!is_nil(&1["receipt"]))))
      end)
  end

  defp layout_covers_inputs?(_, _), do: true

  def verify_candidate(context, frozen, bytes, operation \\ :read) do
    deadline = System.monotonic_time(:millisecond) + @verification_ms

    with {:ok, value} <-
           CanonicalJSON.decode_evidence(
             frozen.bytes,
             CanonicalJSON.limits(16_777_216, 8_388_608)
           ),
         true <- Serialization.sha256(frozen.bytes) == frozen.digest,
         true <- layout_covers_inputs?(operation, value),
         {:ok, verified} <-
           verify_inputs(
             context,
             %{value: value, freeze_id: frozen.freeze_id, digest: frozen.digest},
             operation,
             deadline
           ),
         {:ok, built} <- build(verified),
         true <- built.bytes == bytes do
      :ok
    else
      {:error, reason}
      when reason in [
             :verification_deadline,
             :writer_active,
             :root_owner_unavailable,
             :root_scope_unavailable,
             :root_ownership_lost,
             :root_owner_required,
             :change_stamp_unavailable,
             :manifest_capacity,
             :mej1_capacity,
             :artifact_inventory_capacity,
             :root_entry_capacity,
             :root_allocation_unknown
           ] ->
        {:error, reason}

      {:error, {kind, _}} = error when kind in [:read_failed, :unknown] ->
        error

      _ ->
        {:error, :unaccounted_manifest}
    end
  end

  def build(%{frozen: frozen, streams: streams}) do
    value = frozen.value
    s = value["session"]

    defects =
      Enum.flat_map(Enum.sort(streams), fn {name, entry} ->
        for code <- stream_defects(entry), do: %{"stream" => name, "code" => code}
      end) ++
        for fact <- value["facts"],
            fact["type"] in ["duplicate_conflict", "quarantine", "interrupted"],
            do: %{"code" => fact["type"], "stream" => fact["body"]["stream"]}

    defects =
      if s["profile"] == "plx_spot_check" and value["inventory"] == [],
        do: defects ++ [%{"code" => "empty_inventory"}],
        else: defects

    manifest = %{
      "schema" => "medfabric.acquisition-manifest.v4",
      "freeze_id" => frozen.freeze_id,
      "frozen_digest" => frozen.digest,
      "acquisition" => s["id"],
      "encounter" => s["encounter"],
      "source_kind" => s["source_kind"],
      "principal" => s["principal"],
      "profile" => s["profile"],
      "site" => s["site"],
      "boot" => s["boot"],
      "generation" => s["frozen_generation"],
      "repeat_of" => s["repeat_of"],
      "disposition" => value["disposition"],
      "streams" => streams,
      "facts" => value["facts"],
      "commands" => value["commands"],
      "authority" => value["authority"],
      "inventory" => value["inventory"],
      "defects" => defects
    }

    bytes = CanonicalJSON.encode(manifest)

    if byte_size(bytes) <= @manifest_bytes,
      do: {:ok, %{manifest: manifest, bytes: bytes, digest: Serialization.sha256(bytes)}},
      else: {:error, :manifest_capacity}
  end

  defp stream_defects(%{"state" => "no_evidence"}), do: ["no_evidence", "interrupted"]

  defp stream_defects(stream) do
    index = stream["index"]

    if(index["terminal"] == "finished", do: [], else: ["interrupted"]) ++
      if(stream["clock"]["state"] == "bounded", do: [], else: ["clock_unavailable"]) ++
      Enum.map(index["spans"], & &1["code"])
  end

  defp inventory_matches(
         %{
           "profile" => "plx_spot_check",
           "final_inventory" => %{"count" => count, "digest" => digest}
         },
         entries
       ),
       do:
         if(
           count == to_string(length(entries)) and digest == inventory_digest(entries) and
             Enum.all?(Enum.with_index(entries), fn {row, n} ->
               row["event"]["gateway_sequence"] == to_string(n)
             end),
           do: :ok,
           else: {:error, :inventory_conflict}
         )

  defp inventory_matches(%{"profile" => profile, "final_inventory" => final}, _)
       when profile in ["paired_exam", "browser_microphone"],
       do: if(final == %{}, do: :ok, else: {:error, :invalid_finish})

  defp inventory_matches(_, _), do: {:error, :invalid_inventory}

  def verify_review(context, enc, id, actor, digest) do
    with {:ok, manifest} <- promoted(context, enc, id, actor, digest, S.manifest_body_limit()),
         :ok <- verify_full_streams(context, id, manifest) do
      {:ok,
       %{
         kind: :acquisition,
         id: id,
         encounter: enc,
         digest: digest,
         body: manifest,
         verified: true
       }}
    end
  end

  def promoted(context, enc, id, actor, digest, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    with {:ok, manifest} <- S.manifest(Context.reads(context), enc, id, actor, digest, max_bytes),
         {:ok, bytes} <- read_manifest(context, id, digest),
         true <- CanonicalJSON.encode(manifest) == bytes do
      {:ok, manifest}
    else
      _ -> {:error, :unverified_manifest}
    end
  end

  def promoted(_, _, _, _, _, _), do: {:error, :unverified_manifest}

  defp verify_full_streams(context, id, manifest) do
    Enum.reduce_while(manifest["streams"], :ok, fn
      {_, %{"state" => "no_evidence"}}, :ok ->
        {:cont, :ok}

      {name, entry}, :ok ->
        with {:ok, spec} <- Serialization.stream_spec(entry["index"]["stream"]),
             {:ok, prefix} <-
               Storage.recover(attempt_dir(context, id, name, entry["index"]["fence"]),
                 stream: spec,
                 fence: entry["index"]["fence"],
                 root_owner: context.root_owner,
                 timeout: @verification_ms
               ),
             true <-
               prefix.sealed and prefix.index_digest == entry["digest"] and
                 Serialization.to_map(prefix.index) == entry["index"] do
          {:cont, :ok}
        else
          {:error, {:read_failed, _}} = error -> {:halt, error}
          _ -> {:halt, {:error, :unverified_stream}}
        end
    end)
  end

  def read_manifest(context, id, digest) do
    if is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) do
      manifest_scope(context, id, :read, fn ->
        {:completed, read_manifest_checked(context, id, digest)}
      end)
    else
      {:error, :unsafe_manifest}
    end
  end

  defp read_manifest_checked(context, id, digest) do
    with :ok <- DeviceRootLock.trusted_path(root(context, id)),
         path = manifest_path(context, id, digest),
         {:ok, bytes, _stamp} <- Storage.read_bounded_regular_file(path, @manifest_bytes),
         true <- Serialization.sha256(bytes) == digest,
         {:ok, value} <-
           CanonicalJSON.decode_evidence(bytes, CanonicalJSON.limits(@manifest_bytes, 32_000_000)),
         true <- CanonicalJSON.encode(value) == bytes do
      {:ok, bytes}
    else
      {:error, :mej1_capacity} ->
        {:error, {:read_failed, :mej1_capacity}}

      {:error, reason} when reason in [:invalid_regular_file, :invalid_mej1] ->
        {:error, :unsafe_manifest}

      {:error, _} = error ->
        error

      false ->
        {:error, :unsafe_manifest}
    end
  end

  defp manifest_scope(context, id, mode, fun) do
    dir = root(context, id)

    with {:ok, proof} <- RootAuthority.request(context.root_owner, dir),
         {:ok, scope} <- RootAuthority.begin_consumer(context.root_owner, dir, proof, mode) do
      {outcome, result} = fun.()
      :ok = RootAuthority.finish_consumer(context.root_owner, scope, outcome)

      result
    end
  rescue
    _ -> System.halt(1)
  catch
    _, _ -> System.halt(1)
  end

  defp install(context, id, bytes, digest, deadline) do
    manifest_scope(context, id, :write, fn ->
      dir = root(context, id)

      case before_deadline(deadline) do
        :ok -> install_dir(context, id, bytes, digest, dir, deadline)
        error -> {:not_started, error}
      end
    end)
  end

  defp install_dir(context, id, bytes, digest, dir, deadline) do
    with :ok <- File.mkdir_p(dir),
         :ok <- DeviceRootLock.trusted_path(dir),
         {:ok, _} <- RootAuthority.request(context.root_owner, dir),
         :ok <- Storage.sync_directory(Path.dirname(dir)),
         :ok <- Storage.sync_directory(context.artifact_dir),
         :ok <- before_deadline(deadline) do
      install_checked(context, id, bytes, digest, dir)
    else
      {:error, :verification_deadline} = error ->
        {:completed, error}

      {:error, reason} = error
      when reason in [
             :root_ownership_lost,
             :root_owner_unavailable,
             :root_owner_required,
             :untrusted_root
           ] ->
        {:retired_unknown, error}

      {:error, reason} ->
        {:retired_unknown, {:error, {:retired_unknown, reason}}}
    end
  end

  defp install_checked(context, id, bytes, digest, dir) do
    name = Path.basename(manifest_path(context, id, digest))

    case Storage.install_immutable(dir, name, bytes,
           namespace: :manifest,
           max_bytes: @manifest_bytes
         ) do
      :ok ->
        {:completed, confirm_installed_manifest(context, id, digest, bytes)}

      {:error, :immutable_conflict} ->
        {:completed, {:error, :manifest_conflict}}

      {:error, {:read_failed, _}} = error ->
        {:completed, error}

      {:error, {:not_committed, reason}} ->
        {:retired_unknown, {:error, {:retired_unknown, reason}}}

      {:error, {:unknown, reason}} ->
        {:retired_unknown, {:error, {:retired_unknown, reason}}}
    end
  end

  defp confirm_installed_manifest(context, id, digest, bytes) do
    case read_manifest(context, id, digest) do
      {:ok, ^bytes} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :manifest_conflict}
    end
  end

  defp gated(context, id, names, deadline, fun) do
    acquired =
      Enum.reduce_while(Enum.sort(names), {:ok, []}, fn name, {:ok, held} ->
        case AcquisitionIngress.acquire_gate(context, id, name, deadline) do
          :ok -> {:cont, {:ok, [{id, name} | held]}}
          error -> {:halt, {error, held}}
        end
      end)

    finish_acquired_gates(context, acquired, fun)
  end

  defp finish_acquired_gates(context, {:ok, held}, fun) do
    result = evaluate_verification(fun)

    case {finish_gates(context, held, result), result} do
      {:ok, {:retired_effect, _, error}} -> error
      {:ok, result} -> result
      {error, _} -> {:unproved, error}
    end
  end

  defp finish_acquired_gates(context, {error, held}, _fun) do
    case finish_gates(context, held, :not_started) do
      :ok -> physical_outcome(error)
      cleanup -> {:unproved, cleanup}
    end
  end

  defp evaluate_verification(fun) do
    physical_outcome(fun.())
  rescue
    error ->
      LogPrivacy.failure("manifest_verification", error, __STACKTRACE__)
      {:unproved, {:error, :verification_failed}}
  catch
    :exit, reason ->
      LogPrivacy.failure("manifest_verification", reason, __STACKTRACE__)
      {:unproved, {:error, :verification_unknown}}
  end

  defp finish_gates(context, held, result) do
    Enum.reduce(held, :ok, fn key, status ->
      action =
        if match?({:unproved, _}, result) or match?({:retired_effect, ^key, _}, result),
          do: :poison,
          else: :release

      if finish_gate(context.root_owner, key, action) == :ok,
        do: status,
        else: {:error, :verification_cleanup_unknown}
    end)
  end

  defp finish_gate(owner, key, action) do
    gate_action(owner, key, action)
  catch
    :exit, {:timeout, _} -> confirm_gate_finish(owner, key, action)
    :exit, _ -> {:error, :verification_cleanup_unknown}
  end

  defp confirm_gate_finish(owner, key, action) do
    if DeviceRootLock.verification_gate_finished?(owner, key, action),
      do: :ok,
      else: gate_action(owner, key, action)
  catch
    :exit, _ -> {:error, :verification_cleanup_unknown}
  end

  defp gate_action(owner, key, :release), do: DeviceRootLock.release(owner, key)
  defp gate_action(owner, key, :poison), do: DeviceRootLock.poison(owner, key)

  defp before_deadline(deadline) do
    if is_integer(deadline) and System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :verification_deadline}
  end

  defp deadline!(tx, deadline) do
    unless before_deadline(deadline) == :ok, do: S.abort(tx, :verification_deadline)
  end

  defp remaining(deadline, maximum),
    do: max(1, min(maximum, deadline - System.monotonic_time(:millisecond)))
end
