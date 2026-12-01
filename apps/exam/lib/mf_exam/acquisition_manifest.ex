defmodule MedFabric.Exam.AcquisitionManifest do
  @moduledoc "One immutable frozen input, independent bounded verification, and one content-addressed promotion."
  alias MedEx.{CanonicalJSON, Closed, Receipt, Serialization, StreamWriter}
  alias MedEx.Storage.File, as: Storage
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

  def root(context, id), do: Path.join([context.artifact_dir, "acquisitions-v3", S.hash(id)])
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

  @doc "Executed only by an admitted root worker; no SQL checkout survives file verification."
  def run(context, id) do
    with :ok <- DeviceRootLock.verification_slot(context.root_owner, id) do
      result = run_admitted(context, id)
      # Unknown storage completion retains the slot and gates until real quiescence.
      if known_quiescent?(result), do: DeviceRootLock.verification_done(context.root_owner, id)
      result
    end
  end

  defp run_admitted(context, id) do
    with {:ok, s} <- S.settlement(Context.effects(context), id, fn _, s -> s end),
         :ok <- AcquisitionIngress.quiesce(context, id, Map.keys(s.descriptors)),
         :ok <- DeviceRootLock.source_quiescent(context.root_owner, id) do
      gated(context, id, Map.keys(s.descriptors), fn ->
        verify_and_promote(context, id, s.state)
      end)
    end
  end

  defp verify_and_promote(context, id, phase) do
    with :ok <- prepare_freeze(context, id, phase),
         {:ok, frozen} when is_map(frozen) <- S.begin_verification(context.db, id),
         {:ok, verified} <- verify_inputs(context, frozen),
         {:ok, built} <- build(verified),
         :ok <- install(context, id, built.bytes, built.digest),
         {:ok, %{root: root, token: token}} <-
           GenServer.call(
             context.root_owner,
             {:med_ex_root_ownership, root(context, id)},
             1_000
           ),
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
         {:ok, digest} <- S.promote(context.db, id, proof) do
      {:ok, digest}
    else
      {:ok, :blocked} -> {:error, :verification_retry_exhausted}
      {:error, _} = error -> error
    end
  end

  defp prepare_freeze(_context, _id, "finalizing"), do: :ok

  defp prepare_freeze(context, id, "settlement_pending") do
    with {:ok, s} <-
           S.settlement(Context.effects(context), id, fn tx, s ->
             %{
               session: s,
               streams:
                 Map.new(s.descriptors, fn {name, descriptor} ->
                   {name, %{descriptor: descriptor, attempts: S.attempts(tx, id, name)}}
                 end)
             }
           end),
         :ok <- settle_streams(context, id, s),
         {:ok, _} <- S.settlement(Context.effects(context), id, fn tx, s -> S.freeze(tx, s) end) do
      :ok
    end
  end

  defp prepare_freeze(_, _, _), do: {:error, :finalization_not_pending}

  defp settle_streams(context, id, inputs) do
    Enum.reduce_while(Enum.sort(inputs.streams), :ok, fn {name, stream}, :ok ->
      latest = Enum.find(stream.attempts, &(!is_nil(&1.receipt)))

      case settle_stream(context, id, name, stream, latest) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp settle_stream(_, _, _, _, %{state: "terminal_recorded", terminal_status: status})
       when status in ["finished", "interrupted"], do: :ok

  defp settle_stream(_, _, _, _, %{state: "terminal_recorded", terminal_status: "failed"}),
    do: {:error, :failed_terminal}

  defp settle_stream(context, id, name, stream, _latest) do
    with {:ok, spec} <- Serialization.stream_spec(stream.descriptor),
         {:ok, prefix} <-
           AcquisitionIngress.recover_previous(context, id, name, spec, stream.attempts) do
      settle_prefix(context, id, name, spec, prefix)
    end
  end

  defp settle_prefix(_, _, _, _, nil), do: :ok

  defp settle_prefix(_, _, _, _, %{terminal_recorded: true, index: %{terminal: :failed}}),
    do: {:error, :failed_terminal}

  defp settle_prefix(_, _, _, _, %{terminal_recorded: true}), do: :ok

  defp settle_prefix(_, _, _, _, %{receipt: %{durable_sequence: 0, durable_sample: 0}}),
    do: :ok

  defp settle_prefix(context, id, name, spec, prefix),
    do: interrupt_successor(context, id, name, spec, prefix)

  defp interrupt_successor(context, id, name, spec, prefix) do
    with {:ok, attempt} <-
           S.settlement(Context.effects(context), id, fn tx, s ->
             S.reserve_settlement_attempt(tx, s, name)
           end),
         :ok <-
           DeviceRootLock.reserve_attempt(
             context.root_owner,
             id,
             attempt.fence,
             536_870_912,
             120_000
           ),
         dir = attempt_dir(context, id, name, attempt.fence),
         opts = [
           owner: self(),
           stream: spec,
           fence: attempt.fence,
           artifact_dir: dir,
           root_owner: context.root_owner,
           limits: S.writer_limits(spec),
           predecessor: prefix,
           terminal_only: true
         ],
         {:ok, prepared} <- Storage.prepare_successor(dir, opts),
         opts = Keyword.put(opts, :predecessor, prepared),
         {:ok, :ok} <- settlement_terminal(context, id, attempt, opts) do
      DeviceRootLock.attempt_quiescent(context.root_owner, attempt.fence)
    end
  end

  defp settlement_terminal(context, id, attempt, opts) do
    started = System.monotonic_time(:millisecond)

    with {:ok, writer} <-
           S.settlement(Context.effects(context), id, fn tx, s ->
             settlement_authorized!(tx, s, started + 2_000)

             start_settlement_writer(tx, attempt.fence, opts, started)
           end) do
      result = record_settlement_terminal(context, id, attempt, writer)

      if StreamWriter.retire(writer, attempt.fence, 30_000) == :ok,
        do: result,
        else: {:error, :retirement_unknown}
    end
  end

  defp start_settlement_writer(tx, fence, opts, started) do
    case StreamWriter.start_link(
           opts ++
             [
               admit_by: started + 2_000,
               wait_until: System.monotonic_time(:millisecond) + 30_000
             ]
         ) do
      {:ok, writer} ->
        {:ok, initial} = StreamWriter.receipt(writer, fence, 30_000)
        S.record_receipt(tx, fence, initial)
        writer

      error ->
        S.abort(tx, {:terminal_open_unknown, error})
    end
  end

  defp record_settlement_terminal(context, id, attempt, writer) do
    terminal_started = System.monotonic_time(:millisecond)

    S.settlement(Context.effects(context), id, fn tx, s ->
      settlement_authorized!(tx, s, terminal_started + 2_000)

      case StreamWriter.interrupt(
             writer,
             attempt.fence,
             "authority_ended; trailing_loss_unknown",
             %{
               admit_by: terminal_started + 2_000,
               wait_until: System.monotonic_time(:millisecond) + 30_000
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
    unless s.state == "settlement_pending" and is_nil(s.frozen_at) and
             System.monotonic_time(:millisecond) < admit_by,
           do: S.abort(tx, :settlement_not_authorized)
  end

  def verify_inputs(context, frozen, operation \\ :install)

  def verify_inputs(context, %{value: value} = frozen, operation) do
    deadline = System.monotonic_time(:millisecond) + @verification_ms
    id = value["session"]["id"]

    result =
      Enum.reduce_while(Enum.sort(value["streams"]), {:ok, %{}, %{}}, fn {name, stream},
                                                                         {:ok, entries, outputs} ->
        verification = {context, id, deadline, operation, value}
        verify_frozen_stream(verification, name, stream, entries, outputs)
      end)

    with {:ok, streams, outputs} <- result,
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
         true <- remaining > 0,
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
    with {:ok, value} <- CanonicalJSON.decode(frozen.bytes),
         true <-
           CanonicalJSON.encode(value) == frozen.bytes and S.hash(frozen.bytes) == frozen.digest,
         {:ok, verified} <-
           verify_inputs(
             context,
             %{value: value, freeze_id: frozen.freeze_id, digest: frozen.digest},
             :read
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
      do: {:ok, %{manifest: manifest, bytes: bytes, digest: S.hash(bytes)}},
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
    with {:ok, manifest} <- promoted(context, enc, id, actor, digest),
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

  def promoted(context, enc, id, actor, digest) do
    with {:ok, manifest} <- S.manifest(context.db, enc, id, actor, digest),
         {:ok, bytes} <- read_manifest(context, id, digest),
         true <- CanonicalJSON.encode(manifest) == bytes do
      {:ok, manifest}
    else
      _ -> {:error, :unverified_manifest}
    end
  end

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
         {:ok, %{type: :regular, size: size}} <- File.lstat(manifest_path(context, id, digest)),
         true <- size in 1..@manifest_bytes,
         {:ok, bytes} <- File.read(manifest_path(context, id, digest)),
         true <- byte_size(bytes) == size and S.hash(bytes) == digest,
         {:ok, value} <- CanonicalJSON.decode(bytes),
         true <- CanonicalJSON.encode(value) == bytes do
      {:ok, bytes}
    else
      _ -> {:error, :unsafe_manifest}
    end
  end

  defp install(context, id, bytes, digest) do
    dir = root(context, id)

    with :ok <- File.mkdir_p(dir),
         :ok <- DeviceRootLock.trusted_path(dir),
         {:ok, _} <- GenServer.call(context.root_owner, {:med_ex_root_ownership, dir}, 1_000) do
      install_checked(context, id, bytes, digest, dir)
    end
  end

  defp install_checked(context, id, bytes, digest, dir) do
    path = manifest_path(context, id, digest)

    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        if(read_manifest(context, id, digest) == {:ok, bytes},
          do: DeviceRootLock.sync_directory(dir),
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
           :ok <- DeviceRootLock.sync_directory(dir),
           {:ok, ^bytes} <- read_manifest(context, id, digest),
           do: :ok,
           else: (_ -> {:error, :manifest_install_unknown})
    after
      File.rm(temp)
    end
  end

  defp gated(context, id, names, fun) do
    acquired =
      Enum.reduce_while(Enum.sort(names), {:ok, []}, fn name, {:ok, held} ->
        case AcquisitionIngress.acquire_gate(context, id, name) do
          :ok -> {:cont, {:ok, [{id, name} | held]}}
          error -> {:halt, {error, held}}
        end
      end)

    case acquired do
      {:ok, held} ->
        result = evaluate_verification(fun)
        finish_gates(context, held, result)
        result

      {error, held} ->
        Enum.each(held, &DeviceRootLock.release(context.root_owner, &1))
        error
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
    if known_quiescent?(result) do
      Enum.each(held, &DeviceRootLock.release(context.root_owner, &1))
    else
      Enum.each(held, &DeviceRootLock.poison(context.root_owner, &1))
    end
  end

  def known_quiescent?({:ok, _}), do: true
  def known_quiescent?({:error, {:not_committed, _}}), do: true

  def known_quiescent?({:error, reason}) when is_atom(reason),
    do:
      reason not in [
        :writer_active,
        :effect_in_flight,
        :prior_effect_not_quiescent,
        :prior_owner_alive,
        :verification_unknown,
        :verification_failed,
        :retirement_unknown,
        :manifest_install_unknown,
        :verification_cleanup_unknown,
        :ingress_outcome_unknown,
        :outcome_unknown,
        :recovery_effect_unknown
      ]

  def known_quiescent?(_), do: false
end
