defmodule MedFabric.Exam.AcquisitionIngress do
  @moduledoc "Serial source owner: SQL-free staging, one immutable authorized group, gate retained through actual quiescence."
  use GenServer, restart: :temporary, shutdown: 35_000

  alias MedEx.{
    CheckpointSchedule,
    Closed,
    Receipt,
    Serialization,
    Staged,
    StreamWriter
  }

  alias MedEx.Storage.File, as: Storage
  alias MedEx.Wire.FrameV1

  alias MedFabric.Exam.{
    AcquisitionManifest,
    AcquisitionRecovery,
    AcquisitionWorkflow,
    Context,
    DeviceRootLock,
    LogPrivacy,
    PersistedFrame
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  @wait 30_000

  def start_link({context, key}),
    do:
      GenServer.start_link(__MODULE__, {context, key},
        name: {:via, Registry, {context.registry, key}}
      )

  def init({context, key}) do
    Process.flag(:trap_exit, true)
    {:ok, schedule} = CheckpointSchedule.new(250)

    {:ok,
     %{
       context: context,
       key: key,
       writer: nil,
       bind: nil,
       receipt: nil,
       attempt: nil,
       spec: nil,
       socket: nil,
       monitor: nil,
       gate: false,
       retiring: false,
       schedule: schedule,
       timer: nil,
       staged: nil,
       latest: nil,
       preview_token: nil
     }}
  end

  def open(context, bind, name, digest) when name in ["audio", "ecg"] do
    case DynamicSupervisor.start_child(context.writers, {__MODULE__, {context, {bind.id, name}}}) do
      {:ok, pid} ->
        open_call(pid, bind, name, digest)

      {:error, {:already_started, pid}} ->
        open_call(pid, bind, name, digest)

      failure ->
        LogPrivacy.failure("ingress_start_#{name}", failure)
        {:error, :ingress_unavailable}
    end
  end

  def open(_, _, _, _), do: {:error, :unknown_stream}

  defp open_call(pid, bind, name, digest) do
    case GenServer.call(pid, {:open, bind, name, digest}, 40_000) do
      {:ok, result} -> {:ok, pid, result}
      error -> error
    end
  catch
    :exit, reason ->
      LogPrivacy.failure("ingress_open_#{name}", reason, __STACKTRACE__)
      {:error, :ingress_outcome_unknown}
  end

  def call(pid, operation), do: GenServer.call(pid, operation, 40_000)

  def handle_call({:open, bind, name, digest}, {socket, _}, s) do
    with :ok <- acquire_gate(s.context, bind.id, name),
         :ok <- retire_writer(s),
         {:ok, {attempt, spec, history}} <- open_reservation(s, bind, name, digest),
         {:ok, prior} <- recover_previous(s.context, bind.id, name, spec, history),
         {:ok, result, writer} <- open_reserved(s.context, bind, name, attempt, spec, prior) do
      if s.monitor, do: Process.demonitor(s.monitor, [:flush])
      :ok = DeviceRootLock.bind_connection(s.context.root_owner, s.key, bind.connection, socket)

      next = %{
        cancel(s)
        | writer: writer,
          bind: bind,
          socket: socket,
          monitor: Process.monitor(socket),
          attempt: attempt,
          spec: spec,
          receipt: result.receipt,
          gate: true,
          retiring: false,
          staged: nil
      }

      if result.terminal do
        :ok = DeviceRootLock.release(s.context.root_owner, s.key)
        {:stop, :normal, {:ok, result}, %{next | gate: false}}
      else
        preview_token = AcquisitionWorkflow.register(s.context, bind, spec)
        {:reply, {:ok, result}, %{next | preview_token: preview_token}}
      end
    else
      {:reservation_refused, error} ->
        :ok = DeviceRootLock.release(s.context.root_owner, s.key)
        {:stop, :normal, error, %{s | gate: false, retiring: true, writer: nil}}

      {:error, reason} = error
      when reason in [
             :root_resource_capacity,
             :resource_measurement_changed,
             :invalid_stream,
             :inactive,
             :closure_capacity_exhausted,
             :readmission_required
           ] ->
        DeviceRootLock.release(s.context.root_owner, s.key)
        {:stop, :normal, error, %{s | gate: false, retiring: true}}

      error ->
        {:stop, :normal, error, %{s | gate: true, retiring: true}}
    end
  end

  def handle_call(:retire, _, s) do
    s = cancel(%{s | retiring: true})

    case retire_writer(s) do
      :ok ->
        if s.gate, do: DeviceRootLock.release(s.context.root_owner, s.key)
        {:stop, :normal, :ok, %{s | writer: nil, gate: false}}

      error ->
        {:stop, :normal, error, s}
    end
  end

  def handle_call(op, {socket, _}, %{socket: socket, writer: writer, retiring: false} = s)
      when is_pid(writer) do
    case operation(s, op) do
      {:ok, value, next} ->
        if Map.get(value, :terminal) do
          :ok = DeviceRootLock.release(s.context.root_owner, s.key)
          {:stop, :normal, {:ok, value}, %{cancel(next) | gate: false, writer: nil}}
        else
          {:reply, {:ok, value}, next}
        end

      {:refused, reason, next} ->
        # Refusal invalidates the complete pipelined binding before any later stage.
        settled = retire_writer(next)

        if settled == :ok and next.gate,
          do: DeviceRootLock.release(next.context.root_owner, next.key)

        {:stop, :normal, {:error, {:not_committed, reason}},
         %{cancel(next) | retiring: true, gate: settled != :ok}}

      {:error, _} = failure ->
        LogPrivacy.failure("ingress_operation_#{elem(s.key, 1)}", failure)
        settled = retire_writer(%{s | retiring: true})
        if settled == :ok and s.gate, do: DeviceRootLock.release(s.context.root_owner, s.key)

        {:stop, :normal, {:error, :outcome_unknown},
         %{cancel(s) | retiring: true, gate: settled != :ok}}
    end
  end

  def handle_call(_, _, s), do: {:reply, {:error, :stale_connection}, s}

  defp operation(s, {:frame, raw}) do
    with {:ok, wire} <- FrameV1.decode(raw),
         true <- PersistedFrame.valid?(wire),
         {:ok, frame} <- FrameV1.bind(wire, s.attempt.number, s.spec),
         {:ok, %Staged{} = staged} <- StreamWriter.push(s.writer, s.attempt.fence, frame, @wait) do
      latest = if staged.classification == :fresh, do: raw, else: s.latest
      staged_result(%{s | latest: latest}, staged, false)
    else
      false ->
        {:refused, :invalid_frame, s}

      {:error, reason} when reason in [:unbound_handle, :descriptor_mismatch] ->
        {:refused, :invalid_frame, s}

      {:error, :duplicate_conflict} ->
        conflict(s)

      {:error, {:staging_unknown, _}} = failure ->
        LogPrivacy.failure("ingress_stage_#{elem(s.key, 1)}", failure)
        {:error, :outcome_unknown}

      {:error, reason} ->
        {:refused, reason, s}
    end
  end

  defp operation(s, {:gap, msg}) do
    with true <- is_nil(s.staged) or s.staged.pending_operations == 0,
         {:ok, first} <- Serialization.parse_uint64(msg["first"]),
         {:ok, last} <- Serialization.parse_uint64(msg["end"]),
         {:ok, seq} <- Serialization.parse_uint64(msg["first_sequence"]),
         {:ok, next} <- Serialization.parse_uint64(msg["next_sequence"]),
         true <- PersistedFrame.gap?(seq, next, first, last) and msg["irreversible"] == true,
         gap = %{
           id: msg["id"],
           first_sequence: seq,
           next_sequence: next,
           irreversible: true,
           span: %MedEx.IntegritySpan{
             stream_id: s.spec.stream_id,
             source_epoch: s.spec.source_epoch,
             code: :source_gap,
             source: to_string(s.bind.source_kind),
             first_sample: first,
             end_sample: last,
             context: %{"cause" => msg["cause"]}
           }
         },
         {:ok, %Staged{} = staged} <-
           StreamWriter.record_gap(s.writer, s.attempt.fence, gap, @wait) do
      staged_result(s, staged, true)
    else
      {:error, :duplicate_conflict} ->
        conflict(s)

      {:error, {:staging_unknown, _}} = failure ->
        LogPrivacy.failure("ingress_stage_#{elem(s.key, 1)}", failure)
        {:error, :outcome_unknown}

      false ->
        {:refused, :invalid_gap, s}

      {:error, reason} ->
        {:refused, reason, s}
    end
  end

  defp operation(%{staged: nil} = s, :checkpoint),
    do: {:ok, %{receipt: s.receipt, terminal: false}, s}

  defp operation(%{staged: %{pending_operations: 0}} = s, :checkpoint),
    do: {:ok, %{receipt: s.receipt, terminal: false}, s}

  defp operation(s, :checkpoint), do: protected(s, :checkpoint)

  defp operation(s, {:finish, q, n, reason}) do
    with {:ok, sequence} <- Serialization.parse_uint64(q),
         {:ok, sample} <- Serialization.parse_uint64(n),
         true <-
           (is_nil(s.staged) or s.staged.pending_operations == 0) and
             {sequence, sample} == {s.receipt.durable_sequence, s.receipt.durable_sample} do
      protected(s, {:finish, reason})
    else
      _ -> {:refused, :finish_mismatch, s}
    end
  end

  defp operation(_, _), do: {:error, :unsupported}

  defp staged_result(s, %Staged{classification: :committed_duplicate}, _),
    do: {:ok, %{receipt: s.receipt, terminal: false, unsolicited: true}, s}

  defp staged_result(s, staged, drain) do
    {decision, schedule} = CheckpointSchedule.plan(s.schedule, staged, now(), drain)
    next = %{s | staged: staged, schedule: schedule}

    case decision do
      :due ->
        protected(next, :checkpoint)

      :idle ->
        {:ok, %{staged: staged}, cancel(next)}

      {:at, deadline, token} ->
        next =
          if next.timer,
            do: next,
            else: %{
              next
              | timer:
                  Process.send_after(self(), {:checkpoint_due, token}, max(0, deadline - now()))
            }

        {:ok, %{staged: staged}, next}
    end
  end

  defp conflict(s) do
    case protected(s, :fail_conflict) do
      {:ok, _, next} ->
        S.block_acquisition(s.context.db, s.bind.id, :duplicate_conflict)
        {:error, {:conflict, next.receipt}}

      error ->
        error
    end
  end

  defp protected(s, operation) do
    # No stage message can be processed while this owner submits the one checked group.
    protected_started = System.monotonic_time(:microsecond)

    result =
      S.effect(Context.effects(s.context), s.bind, fn tx, _current, admit_by ->
        commit_writer_effect(tx, s, operation, admit_by)
      end)

    if operation == :checkpoint, do: checkpoint_timing(:checkpoint, protected_started, s)

    case result do
      {:ok, %{receipt: receipt} = value} ->
        if s.latest && operation == :checkpoint,
          do: AcquisitionWorkflow.publish(s.bind, s.spec, s.latest, s.preview_token)

        if value.terminal and quiesce_closed(s) != :ok,
          do: {:error, :retirement_unknown},
          else: {:ok, value, clear_stage(%{s | receipt: receipt, latest: nil})}

      failure ->
        LogPrivacy.failure("ingress_effect_#{elem(s.key, 1)}", failure)
        {:error, :outcome_unknown}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      LogPrivacy.failure("ingress_effect", error, __STACKTRACE__)
      {:error, :outcome_unknown}
  catch
    :exit, reason ->
      LogPrivacy.failure("ingress_effect", reason, __STACKTRACE__)
      {:error, :outcome_unknown}
  end

  defp commit_writer_effect(tx, s, operation, admit_by) do
    # Confirm backend still responds before submission. The original cutoff is never refreshed.
    S.rows(tx, "SELECT 1", [])
    if now() >= admit_by, do: S.abort(tx, :admission_expired)
    deadlines = %{admit_by: admit_by, wait_until: now() + @wait}
    writer_started = System.monotonic_time(:microsecond)

    value =
      case operation do
        :checkpoint ->
          StreamWriter.checkpoint(s.writer, s.attempt.fence, deadlines)

        :fail_conflict ->
          StreamWriter.fail_conflict(s.writer, s.attempt.fence, deadlines)

        {:finish, nil} ->
          StreamWriter.finish(s.writer, s.attempt.fence, deadlines)

        {:finish, reason} ->
          StreamWriter.interrupt(s.writer, s.attempt.fence, reason, deadlines)
      end

    if operation == :checkpoint, do: checkpoint_timing(:writer_checkpoint, writer_started, s)

    persist_effect_result(tx, s, operation, value)
  end

  defp persist_effect_result(tx, s, operation, value) do
    case value do
      {:ok, %Receipt{} = receipt} ->
        :ok = observe!(tx, s.receipt, receipt)
        S.record_receipt(tx, s.attempt.fence, receipt)
        %{receipt: receipt, terminal: false, unsolicited: operation == :checkpoint}

      {:ok, %Closed{} = closed} ->
        :ok = observe!(tx, s.receipt, closed.receipt)
        S.record_receipt(tx, s.attempt.fence, closed.receipt, closed)

        %{
          receipt: closed.receipt,
          terminal: true,
          terminal_kind: closed.status,
          reason: closed.reason
        }

      error ->
        S.abort(tx, {:effect_failed, error})
    end
  end

  defp checkpoint_timing(stage, started, s) do
    :telemetry.execute(
      [:mf_exam, :acquisition_ingress, stage],
      %{duration_us: System.monotonic_time(:microsecond) - started},
      %{stream: elem(s.key, 1)}
    )
  end

  defp observe!(tx, old, receipt) do
    case Receipt.observe(old, receipt) do
      :ok -> :ok
      _ -> S.abort(tx, :receipt_conflict)
    end
  end

  def handle_info({:checkpoint_due, token}, %{retiring: false} = s) do
    if CheckpointSchedule.matches?(s.schedule, token) do
      case operation(%{s | timer: nil}, :checkpoint) do
        {:ok, %{receipt: receipt}, next} ->
          send(s.socket, {:acquisition_durable, s.bind.connection, receipt})
          {:noreply, next}

        failure ->
          LogPrivacy.failure("ingress_timer_#{elem(s.key, 1)}", failure)
          send(s.socket, {:acquisition_failed, s.bind.connection})
          retire_writer(%{s | retiring: true})
          {:stop, :normal, %{cancel(s) | retiring: true}}
      end
    else
      {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = s) do
    result = retire_writer(s)
    if result == :ok and s.gate, do: DeviceRootLock.release(s.context.root_owner, s.key)
    {:stop, :normal, %{cancel(s) | retiring: true}}
  end

  def handle_info({:EXIT, writer, reason}, %{writer: writer} = s) do
    LogPrivacy.failure("ingress_writer_exit_#{elem(s.key, 1)}", reason)
    send(s.socket, {:acquisition_failed, s.bind.connection})
    {:stop, :normal, %{cancel(s) | retiring: true}}
  end

  def handle_info(_, s), do: {:noreply, s}

  def terminate(_, s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    # Request actual SDK retirement before a normal supervisor shutdown can
    # remove this owner. The root gate still requires storage reconciliation.
    if is_pid(s.writer) and Process.alive?(s.writer) do
      if StreamWriter.retire(s.writer, s.attempt.fence, @wait) == :ok,
        do: DeviceRootLock.attempt_quiescent(s.context.root_owner, s.attempt.fence)
    end

    :ok
  catch
    :exit, reason ->
      LogPrivacy.failure("ingress_terminate", reason, __STACKTRACE__)
      :ok
  end

  defp cancel(s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    %{s | timer: nil}
  end

  defp clear_stage(s) do
    {:idle, schedule} =
      CheckpointSchedule.plan(s.schedule, %{pending_operations: 0}, now(), false)

    %{cancel(s) | staged: nil, schedule: schedule}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp open_reservation(s, bind, name, digest) do
    # A normal SQL refusal preceded writer preparation. The prior writer has
    # already retired, so there is no new storage effect to reconcile.
    case S.reserve_stream(Context.effects(s.context), bind, name, digest) do
      {:error, _} = error -> {:reservation_refused, error}
      success -> success
    end
  end

  defp open_reserved(_context, _bind, _name, _attempt, _spec, %{terminal_recorded: true} = prior) do
    {:ok,
     %{
       receipt: prior.receipt,
       terminal: true,
       terminal_kind: prior.index.terminal,
       reason: prior.index.terminal_reason,
       handoff: nil
     }, nil}
  end

  defp open_reserved(context, bind, name, attempt, spec, prior) do
    with true <- is_nil(prior) or prior.fence != attempt.fence,
         opts = [
           owner: self(),
           fence: attempt.fence,
           stream: spec,
           artifact_dir: AcquisitionManifest.attempt_dir(context, bind.id, name, attempt.fence),
           limits: S.writer_limits(spec),
           root_owner: context.root_owner
         ],
         opts = if(prior, do: Keyword.put(opts, :predecessor, prior), else: opts),
         {:ok, _} <- MedEx.RecordingPlan.preflight(opts),
         :ok <-
           DeviceRootLock.reserve_attempt(
             context.root_owner,
             bind.id,
             attempt.fence,
             536_870_912,
             120_000
           ),
         {:ok, opts} <- prepare_successor(opts, prior),
         {:ok, %{writer: writer, receipt: receipt}} <-
           open_writer(context, bind, attempt.fence, opts) do
      {:ok, %{receipt: receipt, handoff: handoff(prior, receipt), terminal: false}, writer}
    else
      false -> {:error, :readmission_required}
      error -> error
    end
  end

  defp handoff(nil, _), do: nil

  defp handoff(prior, receipt) do
    :ok =
      Receipt.handoff(prior.receipt, receipt, %{
        authority: :verified_storage,
        authenticated: true,
        quiescent: true,
        previous: prior.receipt,
        successor: receipt,
        imported: prior
      })

    proof = %{
      "previous" => Receipt.to_map(prior.receipt),
      "successor" => Receipt.to_map(receipt),
      "imported" => Receipt.to_map(prior.receipt),
      "asserted_by" => "authenticated_host"
    }

    case prior.provenance.ancestor_receipts do
      [] -> proof
      ancestors -> Map.put(proof, "ancestors", Enum.map(ancestors, &Receipt.to_map/1))
    end
  end

  defp open_writer(context, bind, fence, opts) do
    S.effect(Context.effects(context), bind, fn tx, _current, admit_by ->
      start_reserved_writer(tx, fence, opts, admit_by)
    end)
  end

  defp start_reserved_writer(tx, fence, opts, admit_by) do
    case StreamWriter.start_link(opts ++ [admit_by: admit_by, wait_until: now() + @wait]) do
      {:ok, writer} ->
        {:ok, receipt} = StreamWriter.receipt(writer, fence, @wait)
        S.record_receipt(tx, fence, receipt)
        %{writer: writer, receipt: receipt}

      error ->
        S.abort(tx, {:open_unknown, error})
    end
  end

  defp prepare_successor(opts, nil), do: {:ok, opts}

  defp prepare_successor(opts, _prior) do
    with {:ok, prepared} <- Storage.prepare_successor(opts[:artifact_dir], opts),
         do: {:ok, Keyword.put(opts, :predecessor, prepared)}
  end

  defp quiesce_closed(s) do
    with :ok <- StreamWriter.retire(s.writer, s.attempt.fence, @wait),
         do: DeviceRootLock.attempt_quiescent(s.context.root_owner, s.attempt.fence)
  end

  defp retire_writer(%{writer: nil}), do: :ok

  defp retire_writer(s) do
    if Process.alive?(s.writer), do: StreamWriter.retire(s.writer, s.attempt.fence, @wait)

    with {:ok, _} <-
           recover_previous(s.context, s.bind.id, elem(s.key, 1), s.spec, [
             %{s.attempt | receipt: Receipt.to_map(s.receipt)}
           ]),
         :ok <- DeviceRootLock.attempt_quiescent(s.context.root_owner, s.attempt.fence) do
      if S.phase(s.context.db, s.bind.id) != {:ok, "capturing"},
        do: DeviceRootLock.source_quiescent(s.context.root_owner, s.bind.id)

      :ok
    end
  catch
    :exit, reason ->
      LogPrivacy.failure("ingress_retire", reason, __STACKTRACE__)
      {:error, :prior_effect_not_quiescent}
  end

  def recover_previous(
        context,
        id,
        name,
        spec,
        attempts,
        deadline \\ System.monotonic_time(:millisecond) + 300_000
      )

  def recover_previous(_, _, _, _, [], _), do: {:ok, nil}

  def recover_previous(context, id, name, spec, [attempt | rest], deadline) do
    dir = AcquisitionManifest.attempt_dir(context, id, name, attempt.fence)

    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :verification_deadline}

      is_nil(attempt.receipt) and
          File.lstat(Path.join(dir, "stream.mejournal")) == {:error, :enoent} ->
        recover_unpublished(context, id, name, spec, dir, attempt, rest, deadline)

      true ->
        recover_published(context, id, dir, spec, attempt, deadline)
    end
  end

  defp recover_unpublished(context, id, name, spec, dir, attempt, rest, deadline) do
    # A missing identity is not quiescence: an admitted preparation can still
    # own this directory. The SDK read takes its same-VM lock before :enoent.
    with {:error, :enoent} <-
           Storage.recover(dir,
             stream: spec,
             fence: attempt.fence,
             root_owner: context.root_owner,
             timeout: max(1, min(30_000, deadline - System.monotonic_time(:millisecond)))
           ),
         :ok <- AcquisitionRecovery.unpublished_preparation(dir),
         :ok <-
           DeviceRootLock.unpublished_quiescent(context.root_owner, {id, name}, attempt.fence),
         {:ok, _} <-
           S.settlement(Context.effects(context), id, fn tx, current ->
             mark_unpublished_quiescent(tx, current, attempt.fence)
           end) do
      recover_previous(context, id, name, spec, rest, deadline)
    end
  end

  defp mark_unpublished_quiescent(tx, %{frozen_at: nil}, fence),
    do: S.mark_attempt(tx, fence, "quiescent")

  defp mark_unpublished_quiescent(_, _, _), do: :ok

  defp recover_published(context, id, dir, spec, attempt, deadline) do
    opts = [
      stream: spec,
      fence: attempt.fence,
      root_owner: context.root_owner,
      timeout: max(1, deadline - System.monotonic_time(:millisecond))
    ]

    opts =
      if attempt.receipt,
        do: Keyword.put(opts, :known_receipt, elem(Receipt.parse(attempt.receipt), 1)),
        else: opts

    with {:ok, prefix} <- Storage.confirm_prefix(dir, opts),
         :ok <- single_authorized_progress(attempt.receipt, prefix.receipt),
         {:ok, _} <-
           S.settlement(Context.effects(context), id, fn tx, current ->
             persist_recovered_prefix(tx, current, attempt, prefix)
           end) do
      {:ok, prefix}
    end
  end

  defp persist_recovered_prefix(tx, %{frozen_at: nil}, attempt, prefix) do
    closed = recovered_terminal(prefix)
    S.record_receipt(tx, attempt.fence, prefix.receipt, closed)
    unless closed, do: S.mark_attempt(tx, attempt.fence, "quiescent")
  end

  defp persist_recovered_prefix(tx, _current, attempt, prefix) do
    unless Receipt.exact_prefix?(attempt.receipt, prefix.receipt),
      do: S.abort(tx, :frozen_receipt_changed)

    :ok
  end

  defp recovered_terminal(%{terminal_recorded: true} = prefix),
    do: %Closed{
      receipt: prefix.receipt,
      status: prefix.index.terminal,
      reason: prefix.index.terminal_reason
    }

  defp recovered_terminal(_), do: nil

  defp single_authorized_progress(nil, %{journal_generation: 1}), do: :ok

  defp single_authorized_progress(known, actual) do
    with {:ok, prior} <- Receipt.parse(known),
         :ok <- Receipt.observe(prior, actual),
         true <- actual.journal_generation <= prior.journal_generation + 1 do
      :ok
    else
      _ -> {:error, :unaccounted_physical_progress}
    end
  end

  def acquire_gate(context, id, name, deadline \\ System.monotonic_time(:millisecond) + 300_000) do
    key = {id, name}

    result =
      if System.monotonic_time(:millisecond) < deadline,
        do: DeviceRootLock.gate(context.root_owner, key),
        else: {:error, :verification_deadline}

    case result do
      :ok ->
        :ok

      {:error, :prior_effect_quiescence_required} ->
        recover_gate(context, id, name, key, deadline)

      error ->
        error
    end
  end

  defp recover_gate(context, id, name, key, deadline) do
    with :ok <- DeviceRootLock.recover_gate(context.root_owner, key),
         {:ok, {spec, history}} <-
           S.settlement(Context.effects(context), id, fn tx, s ->
             {:ok, spec} = Serialization.stream_spec(s.descriptors[name])
             {spec, S.attempts(tx, id, name)}
           end),
         {:ok, prefix} <- recover_previous(context, id, name, spec, history, deadline),
         do: DeviceRootLock.settle_gate(context.root_owner, key, prefix)
  end

  def quiesce(context, id, streams, deadline \\ System.monotonic_time(:millisecond) + 300_000) do
    Enum.reduce_while(Enum.sort(streams), :ok, fn name, :ok ->
      result =
        if System.monotonic_time(:millisecond) < deadline,
          do: quiesce_stream(context, id, name, deadline),
          else: {:error, :verification_deadline}

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  defp quiesce_stream(context, id, name, deadline) do
    case Registry.lookup(context.registry, {id, name}) do
      [{pid, _}] ->
        call(pid, :retire)

      [] ->
        with :ok <- acquire_gate(context, id, name, deadline),
             do: DeviceRootLock.release(context.root_owner, {id, name})
    end
  end
end
