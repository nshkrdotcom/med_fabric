defmodule MedFabric.Exam.AcquisitionManifest do
  @moduledoc "One immutable frozen input, independent bounded verification, and one content-addressed promotion."
  alias MedEx.{CanonicalJSON, Closed, Receipt, Serialization, StreamWriter}
  alias MedEx.Storage.File, as: Storage
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Domain.DeviceMeasurement

  alias MedFabric.Exam.{
    AcquisitionFinalizer,
    AcquisitionIngress,
    AcquisitionRecovery,
    ClockObservations,
    Context,
    DeviceRootLock,
    LogPrivacy
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  @manifest_bytes 67_108_864
  @index_bytes 16_777_216
  @verification_ms 300_000

  def root(context, id),
    do: Path.join([context.artifact_dir, "acquisitions-v3", Serialization.sha256(id)])

  def attempt_dir(context, id, name, fence), do: Path.join([root(context, id), name, fence])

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

        phase when phase in ["settlement_pending", "finalizing"] ->
          # Polling observes DB state. The scanner owns unique work admission.
          {:ok, status}

        _ ->
          {:ok, status}
      end
    end
  end

  defp begin_finalization(context, bind, final) do
    with {:ok, pending} <-
           S.accept_final(context.db, bind, final, ClockObservations.wall_mapping()) do
      AcquisitionFinalizer.wake(context)
      {:ok, pending}
    end
  end

  def recover(context) do
    AcquisitionRecovery.startup(context)
  end

  def settle_interrupted(context, id) do
    with {:ok, _} <- S.finish_expiry(context.db, id, ClockObservations.wall_mapping()) do
      AcquisitionFinalizer.wake(context)
      {:ok, %{phase: "settlement_pending"}}
    end
  end

  @doc "Executed only by an admitted root worker with its original absolute deadline."
  def run(context, id, deadline) do
    with :ok <- before_deadline(deadline),
         :ok <- DeviceRootLock.verification_slot(context.root_owner, id) do
      result = evaluate_verification(fn -> run_admitted(context, id, deadline) end)
      finish_verification_slot(context, id, result)
    end
  catch
    :exit, _ -> {:error, :verification_unknown}
  end

  defp finish_verification_slot(context, id, result) do
    if known_quiescent?(result) do
      case DeviceRootLock.verification_done(context.root_owner, id) do
        :ok -> result
        _ -> {:error, :verification_cleanup_unknown}
      end
    else
      result
    end
  end

  defp run_admitted(context, id, deadline) do
    with :ok <- before_deadline(deadline),
         {:ok, s} <- S.settlement(Context.effects(context), id, fn _, s -> s end),
         :ok <- AcquisitionIngress.quiesce(context, id, Map.keys(s.descriptors), deadline),
         :ok <- DeviceRootLock.source_quiescent(context.root_owner, id),
         :ok <- before_deadline(deadline) do
      gated(context, id, Map.keys(s.descriptors), deadline, fn ->
        verify_and_promote(context, id, s.state, deadline)
      end)
    end
  end

  defp verify_and_promote(context, id, phase, deadline) do
    with :ok <- prepare_freeze(context, id, phase, deadline),
         :ok <- before_deadline(deadline),
         {:ok, frozen} when is_map(frozen) <-
           S.begin_verification(Context.effects(context), id, deadline),
         {:ok, verified} <- verify_inputs(context, frozen, :install, deadline),
         :ok <- before_deadline(deadline),
         {:ok, built} <- build(verified),
         :ok <- before_deadline(deadline),
         :ok <- install(context, id, built.bytes, built.digest, deadline),
         {:ok, %{root: root, token: token}} <- root_proof(context, root(context, id)),
         proof = %{
           root_owner: context.root_owner,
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
         {:ok, digest} <- S.promote(Context.effects(context), id, proof, deadline) do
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
        {:error, :verification_unknown}

      {:error, _} = error ->
        error
    end
  end

  defp root_proof(context, path) do
    case RootAuthority.request(context.root_owner, path) do
      {:ok, _} = proof -> proof
      _ -> {:error, :verification_unknown}
    end
  end

  defp prepare_freeze(_context, _id, "finalizing", deadline), do: before_deadline(deadline)

  defp prepare_freeze(context, id, "settlement_pending", deadline) do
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
         {:ok, _} <-
           S.settlement(Context.effects(context), id, fn tx, s ->
             deadline!(tx, deadline)
             S.freeze(tx, s)
           end) do
      :ok
    end
  end

  defp prepare_freeze(_, _, _, _), do: {:error, :finalization_not_pending}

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
           AcquisitionIngress.recover_previous(context, id, name, spec, history, deadline) do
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
             {:settlement, name}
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
      {:error, {:database_busy, _}} -> {:error, :settlement_reservation_unconfirmed}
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
           {:ok, prepared} <- Storage.prepare_successor(dir, opts),
           :ok <- before_deadline(deadline),
           {:ok, :ok} <-
             settlement_terminal(
               context,
               id,
               attempt,
               Keyword.put(opts, :predecessor, prepared),
               deadline
             ),
           do: :ok

    # A known pre-effect expiry can retire the logical reservation. Unknown
    # preparation or writer completion leaves the root charged and poisoned.
    if result == :ok or result == {:error, :verification_deadline} do
      case DeviceRootLock.attempt_quiescent(context.root_owner, attempt.fence) do
        :ok -> result
        _ -> {:error, :verification_cleanup_unknown}
      end
    else
      result
    end
  end

  defp settlement_terminal(context, id, attempt, opts, deadline) do
    started = System.monotonic_time(:millisecond)

    with :ok <- before_deadline(deadline),
         {:ok, writer} <-
           S.settlement(Context.effects(context), id, fn tx, s ->
             settlement_authorized!(tx, s, min(deadline, started + 2_000))
             start_settlement_writer(tx, attempt.fence, opts, started, deadline)
           end) do
      result = record_settlement_terminal(context, id, attempt, writer, deadline)

      if StreamWriter.retire(writer, attempt.fence, 30_000) == :ok,
        do: result,
        else: {:error, :retirement_unknown}
    end
  end

  defp start_settlement_writer(tx, fence, opts, started, deadline) do
    case StreamWriter.start_link(
           opts ++
             [
               admit_by: min(deadline, started + 2_000),
               wait_until: min(deadline, System.monotonic_time(:millisecond) + 30_000)
             ]
         ) do
      {:ok, writer} ->
        case StreamWriter.receipt(writer, fence, remaining(deadline, 30_000)) do
          {:ok, initial} ->
            S.record_receipt(tx, fence, initial)
            writer

          error ->
            S.abort(tx, {:terminal_open_unknown, error})
        end

      error ->
        S.abort(tx, {:terminal_open_unknown, error})
    end
  end

  defp record_settlement_terminal(context, id, attempt, writer, deadline) do
    terminal_started = System.monotonic_time(:millisecond)

    S.settlement(Context.effects(context), id, fn tx, s ->
      settlement_authorized!(tx, s, min(deadline, terminal_started + 2_000))

      case StreamWriter.interrupt(
             writer,
             attempt.fence,
             "authority_ended; trailing_loss_unknown",
             %{
               admit_by: min(deadline, terminal_started + 2_000),
               wait_until: min(deadline, System.monotonic_time(:millisecond) + 30_000)
             }
           ) do
        {:ok, %Closed{} = closed} ->
          S.record_receipt(tx, attempt.fence, closed.receipt, closed)
          :ok

        error ->
          S.abort(tx, {:terminal_unknown, error})
      end
    end)
  end

  defp settlement_authorized!(tx, s, admit_by) do
    deadline!(tx, admit_by)

    unless s.state == "settlement_pending" and is_nil(s.frozen_at),
      do: S.abort(tx, :settlement_not_authorized)
  end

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
         {:ok, prefix} <-
           verify_terminal(operation, attempt_dir(context, id, name, latest["fence"]),
             stream: spec,
             fence: latest["fence"],
             known_receipt: known,
             root_owner: context.root_owner,
             timeout: remaining
           ),
         true <- prefix.sealed and Receipt.exact_prefix?(known, prefix.receipt),
         true <-
           to_string(prefix.index.terminal) == latest["terminal_status"] and
             prefix.index.terminal_reason == latest["terminal_reason"],
         index = Serialization.to_map(prefix.index),
         true <- byte_size(CanonicalJSON.encode(index)) <= @index_bytes do
      entry = %{
        "digest" => prefix.index_digest,
        "index" => index,
        "clock" => ClockObservations.freeze(name, spec, facts)
      }

      output = %{
        fence: latest["fence"],
        receipt: latest["receipt"],
        index: index,
        digest: prefix.index_digest
      }

      {:cont, {:ok, Map.put(entries, name, entry), Map.put(outputs, name, output)}}
    else
      {:error, _} = error -> {:halt, error}
      _ -> {:halt, {:error, :unverified_stream}}
    end
  end

  defp verify_terminal(:install, dir, opts), do: Storage.reconcile_terminal(dir, opts)
  defp verify_terminal(:read, dir, opts), do: Storage.recover(dir, opts)

  def verify_candidate(context, frozen, bytes) do
    deadline = System.monotonic_time(:millisecond) + @verification_ms

    with {:ok, value} <- CanonicalJSON.decode(frozen.bytes),
         true <-
           CanonicalJSON.encode(value) == frozen.bytes and
             Serialization.sha256(frozen.bytes) == frozen.digest,
         {:ok, verified} <-
           verify_inputs(
             context,
             %{value: value, freeze_id: frozen.freeze_id, digest: frozen.digest},
             :read,
             deadline
           ),
         {:ok, built} <- build(verified),
         true <- built.bytes == bytes,
         do: :ok,
         else: (_ -> {:error, :unaccounted_manifest})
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
      "schema" => "medfabric.acquisition-manifest.v3",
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
          _ -> {:halt, {:error, :unverified_stream}}
        end
    end)
  end

  def read_manifest(context, id, digest) do
    with true <- is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
         :ok <- DeviceRootLock.trusted_path(root(context, id)),
         path = manifest_path(context, id, digest),
         {:ok, bytes, _stamp} <-
           MedEx.Storage.File.read_bounded_regular_file(path, @manifest_bytes),
         true <- Serialization.sha256(bytes) == digest,
         {:ok, value} <- CanonicalJSON.decode(bytes),
         true <- CanonicalJSON.encode(value) == bytes do
      {:ok, bytes}
    else
      _ -> {:error, :unsafe_manifest}
    end
  end

  defp install(context, id, bytes, digest, deadline) do
    dir = root(context, id)

    with :ok <- before_deadline(deadline),
         :ok <- File.mkdir_p(dir),
         :ok <- DeviceRootLock.trusted_path(dir),
         {:ok, _} <- root_proof(context, dir),
         :ok <- before_deadline(deadline) do
      install_checked(context, id, bytes, digest, dir)
    end
  end

  defp install_checked(context, id, bytes, digest, dir) do
    path = manifest_path(context, id, digest)

    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        if(read_manifest(context, id, digest) == {:ok, bytes},
          do: MedEx.Storage.File.sync_directory(dir),
          else: {:error, :manifest_conflict}
        )

      {:error, :enoent} ->
        install_new(context, id, bytes, digest, path, dir)

      _ ->
        {:error, :manifest_conflict}
    end
  end

  defp install_new(context, id, bytes, digest, path, dir) do
    temp = path <> ".tmp-" <> S.nonce()

    try do
      with {:ok, :ok} <-
             File.open(temp, [:write, :binary, :exclusive], fn io ->
               :ok = IO.binwrite(io, bytes)
               :file.sync(io)
             end),
           result = File.ln(temp, path),
           true <-
             result == :ok or
               (result == {:error, :eexist} and read_manifest(context, id, digest) == {:ok, bytes}),
           :ok <- MedEx.Storage.File.sync_directory(dir),
           {:ok, ^bytes} <- read_manifest(context, id, digest),
           do: :ok,
           else: (_ -> {:error, :manifest_install_unknown})
    after
      File.rm(temp)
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

    case acquired do
      {:ok, held} ->
        result = evaluate_verification(fun)

        case finish_gates(context, held, result) do
          :ok -> result
          _ -> {:error, :verification_cleanup_unknown}
        end

      {error, held} ->
        case finish_gates(context, held, {:ok, :not_started}) do
          :ok -> error
          _ -> {:error, :verification_cleanup_unknown}
        end
    end
  end

  defp evaluate_verification(fun) do
    fun.()
  rescue
    error ->
      LogPrivacy.failure("manifest_verification", error, __STACKTRACE__)
      {:error, :verification_failed}
  catch
    :exit, reason ->
      LogPrivacy.failure("manifest_verification", reason, __STACKTRACE__)
      {:error, :verification_unknown}
  end

  defp finish_gates(context, held, result) do
    Enum.reduce(held, :ok, fn key, status ->
      reply =
        if known_quiescent?(result),
          do: DeviceRootLock.release(context.root_owner, key),
          else: DeviceRootLock.poison(context.root_owner, key)

      if reply == :ok, do: status, else: {:error, :verification_cleanup_unknown}
    end)
  catch
    :exit, _ -> {:error, :verification_cleanup_unknown}
  end

  # Only outcomes proved before a new effect or after synchronous IO cleanup
  # can release a physical reservation. Unknown and unclassified terms fail closed.
  def known_quiescent?({:ok, _}), do: true

  def known_quiescent?({:error, reason})
      when reason in [
             :verification_deadline,
             :verification_busy,
             :verification_resource_capacity,
             :root_resource_capacity,
             :settlement_reservation_unconfirmed,
             :settlement_snapshot_changed,
             :finalization_not_pending,
             :verification_not_pending,
             :verification_retry_exhausted,
             :snapshot_capacity,
             :manifest_capacity,
             :manifest_conflict,
             :unverified_inventory,
             :inventory_conflict,
             :invalid_finish,
             :invalid_inventory,
             :failed_terminal,
             :unverified_stream,
             :closure_capacity_exhausted,
             :settlement_not_authorized,
             :snapshot_changed,
             :promotion_conflict,
             :terminal_conflict,
             :terminal_set_changed,
             :absence_conflict,
             :index_binding_changed
           ],
      do: true

  def known_quiescent?(_), do: false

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
