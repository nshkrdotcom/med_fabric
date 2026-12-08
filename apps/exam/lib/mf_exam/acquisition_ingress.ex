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
  alias MedFabric.Store.Postgres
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
       preview_token: nil,
       first_durable: true,
       operation_id: nil,
       opened_at_us: nil
     }}
  end

  def open(context, bind, name, digest) when name in ["audio", "ecg"] do
    with {:ok, deadline} <- S.open_deadline(Context.effects(context), bind),
         do: open_until(context, bind, name, digest, deadline)
  end

  def open(_, _, _, _), do: {:error, :unknown_stream}

  defp open_until(context, bind, name, digest, deadline, retries \\ 1) do
    case DynamicSupervisor.start_child(context.writers, {__MODULE__, {context, {bind.id, name}}}) do
      {:ok, pid} ->
        open_call(context, pid, bind, name, digest, deadline, retries)

      {:error, {:already_started, pid}} ->
        open_call(context, pid, bind, name, digest, deadline, retries)

      failure ->
        LogPrivacy.failure("ingress_start_#{name}", failure)
        {:error, :ingress_unavailable}
    end
  end

  defp open_call(context, pid, bind, name, digest, deadline, retries) do
    # Monitor before joining the gate. Owner exit wakes this wait even when an
    # old GenServer cannot service an open queued behind retiring disk work.
    ref = Process.monitor(pid)

    try do
      with :ok <- DeviceRootLock.begin_open(context.root_owner, {bind.id, name}, pid, bind),
           :ok <- before_open_deadline(deadline) do
        message = {:open, bind, name, digest, deadline}

        case GenServer.call(pid, message, max(1, deadline - now())) do
          {:ok, result} ->
            with :ok <- before_open_deadline(deadline), do: {:ok, pid, result}

          error ->
            error
        end
      end
    catch
      :exit, {reason, {GenServer, :call, _}} when reason in [:normal, :noproc] ->
        receive do
          {:DOWN, ^ref, :process, ^pid, _} ->
            with true <- retries > 0,
                 :ok <- before_open_deadline(deadline),
                 :ok <-
                   DeviceRootLock.retry_open(context.root_owner, {bind.id, name}, pid, bind) do
              open_until(context, bind, name, digest, deadline, retries - 1)
            else
              _ -> {:error, :ingress_outcome_unknown}
            end
        after
          max(0, deadline - now()) -> {:error, :admission_expired}
        end

      :exit, reason ->
        LogPrivacy.failure("ingress_open_#{name}", reason, __STACKTRACE__)
        {:error, :ingress_outcome_unknown}
    after
      Process.demonitor(ref, [:flush])
    end
  end

  defp before_open_deadline(deadline) do
    if now() < deadline, do: :ok, else: {:error, :admission_expired}
  end

  def call(pid, operation), do: GenServer.call(pid, operation, 40_000)

  def handle_call({:open, bind, name, digest, deadline}, {socket, _}, s) do
    s = %{s | operation_id: operation_id(), opened_at_us: System.monotonic_time(:microsecond)}
    event = %{s | bind: bind}

    with :ok <- before_open_deadline(deadline),
         {:gate, :ok} <- {:gate, acquire_gate(s.context, bind.id, name, deadline)} do
      open_with_gate(%{s | gate: true}, event, bind, name, digest, socket, deadline)
    else
      {:gate, error} ->
        operation_timing(:failure, s.opened_at_us, event, :open, error)
        {:stop, :normal, error, %{s | gate: false, retiring: true}}

      error ->
        operation_timing(:failure, s.opened_at_us, event, :open, error)
        {:stop, :normal, error, %{s | gate: false, retiring: true}}
    end
  end

  def handle_call(:retire, _, s) do
    s = cancel(%{s | retiring: true})

    case retire_and_release(s) do
      :ok ->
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
        settled = retire_and_release(next)

        {:stop, :normal, {:error, {:not_committed, reason}},
         %{cancel(next) | retiring: true, gate: settled != :ok}}

      {:error, _} = failure ->
        LogPrivacy.failure("ingress_operation_#{elem(s.key, 1)}", failure)
        settled = retire_and_release(%{s | retiring: true})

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
        conflict = %{
          fence: s.attempt.fence,
          receipt: Serialization.to_map(next.receipt),
          reason: :duplicate_conflict
        }

        case S.block_acquisition(Context.urgent(s.context), s.bind.id, conflict) do
          {:ok, result} when result in [:blocked, :settlement_owned] ->
            {:error, {:conflict, next.receipt}}

          _ ->
            {:error, :outcome_unknown}
        end

      error ->
        error
    end
  end

  defp protected(s, operation) do
    # Authorization and projection are short transactions. This owner retains
    # its root stream gate while the immutable group performs physical I/O.
    started = System.monotonic_time(:microsecond)
    s = %{s | operation_id: operation_id()}

    try do
      result = authorize_and_commit(s, operation)
      if operation == :checkpoint, do: checkpoint_timing(:checkpoint, started, s)
      effect_result(s, operation, started, result)
    rescue
      error in [DBConnection.ConnectionError, Postgrex.Error] ->
        operation_timing(:failure, started, s, operation, {:error, :database_unavailable})
        LogPrivacy.failure("ingress_effect", error, __STACKTRACE__)
        {:error, :outcome_unknown}
    catch
      :exit, reason ->
        operation_timing(:failure, started, s, operation, {:error, :outcome_unknown})
        LogPrivacy.failure("ingress_effect", reason, __STACKTRACE__)
        {:error, :outcome_unknown}
    end
  end

  defp authorize_and_commit(s, operation) do
    db = Context.effects(s.context)

    admission =
      with {:ok, authorization} <-
             timed(:authorization, s, operation, fn ->
               S.authorize_effect(
                 db,
                 s.bind,
                 s.attempt.fence,
                 operation,
                 s.receipt,
                 now() + 2_000
               )
             end),
           :ok <- Postgres.effect_probe(db, authorization.admit_by),
           :ok <- DeviceRootLock.admit_effect(s.context.root_owner, s.key, authorization),
           do: {:ok, authorization}

    case admission do
      {:ok, authorization} ->
        project_writer_effect(db, s, operation, authorization)

      {:error, {:not_committed, reason}} ->
        {:not_admitted, reason}

      {:error, reason} ->
        {:not_admitted, reason}
    end
  end

  defp project_writer_effect(db, s, operation, authorization) do
    with {:ok, value} <- commit_writer_effect(s, operation, authorization),
         {:ok, _} <-
           timed(:projection, s, operation, fn ->
             S.project_effect(db, authorization, value.receipt, value[:closed])
           end),
         do: {:ok, Map.delete(value, :closed)}
  end

  defp effect_result(s, operation, started, {:not_admitted, reason}),
    do: effect_result(s, operation, started, {:error, {:not_committed, reason}})

  defp effect_result(s, operation, started, {:error, {:not_committed, reason}}) do
    operation_timing(:failure, started, s, operation, {:error, {:not_committed, reason}})
    {:refused, reason, s}
  end

  defp effect_result(s, operation, started, {:ok, %{receipt: receipt} = value}) do
    s = after_checkpoint(s, operation, started, receipt)

    if value.terminal and quiesce_closed(s) != :ok,
      do: {:error, :retirement_unknown},
      else: {:ok, value, clear_stage(%{s | receipt: receipt, latest: nil})}
  end

  defp effect_result(s, operation, started, failure) do
    operation_timing(:failure, started, s, operation, failure)
    LogPrivacy.failure("ingress_effect_#{elem(s.key, 1)}", failure)
    {:error, :outcome_unknown}
  end

  defp after_checkpoint(s, :checkpoint, started, receipt) do
    if s.first_durable do
      operation_timing(:first_durable, s.opened_at_us || started, s, :checkpoint, {:ok, receipt})
    end

    if s.latest, do: AcquisitionWorkflow.publish(s.bind, s.spec, s.latest, s.preview_token)
    %{s | first_durable: false}
  end

  defp after_checkpoint(s, _, _, _), do: s

  defp commit_writer_effect(s, operation, authorization) do
    if now() >= authorization.admit_by do
      {:error, {:not_committed, :admission_expired}}
    else
      deadlines = %{admit_by: authorization.admit_by, wait_until: authorization.admit_by + @wait}
      started = System.monotonic_time(:microsecond)
      operation_timing(:submission, started, s, operation, :submitted)

      value =
        timed(:physical_commit, s, operation, fn ->
          execute_writer(s.writer, s.attempt.fence, operation, deadlines)
        end)

      if operation == :checkpoint, do: checkpoint_timing(:writer_checkpoint, started, s)
      effect_value(s.receipt, operation, value)
    end
  end

  defp execute_writer(writer, fence, :checkpoint, deadlines),
    do: StreamWriter.checkpoint(writer, fence, deadlines)

  defp execute_writer(writer, fence, :fail_conflict, deadlines),
    do: StreamWriter.fail_conflict(writer, fence, deadlines)

  defp execute_writer(writer, fence, {:finish, nil}, deadlines),
    do: StreamWriter.finish(writer, fence, deadlines)

  defp execute_writer(writer, fence, {:finish, reason}, deadlines),
    do: StreamWriter.interrupt(writer, fence, reason, deadlines)

  defp effect_value(previous, operation, {:ok, %Receipt{} = receipt}) do
    with :ok <- Receipt.observe(previous, receipt),
         do: {:ok, %{receipt: receipt, terminal: false, unsolicited: operation == :checkpoint}}
  end

  defp effect_value(previous, _operation, {:ok, %Closed{} = closed}) do
    with :ok <- Receipt.observe(previous, closed.receipt) do
      {:ok,
       %{
         receipt: closed.receipt,
         terminal: true,
         terminal_kind: closed.status,
         reason: closed.reason,
         closed: closed
       }}
    end
  end

  defp effect_value(_previous, _operation, error), do: error

  defp timed(stage, s, operation, fun) do
    started = System.monotonic_time(:microsecond)

    try do
      result = fun.()
      operation_timing(stage, started, s, operation, result)
      result
    rescue
      error ->
        operation_timing(:failure, started, s, operation, {:error, :exception})
        reraise(error, __STACKTRACE__)
    catch
      kind, reason ->
        operation_timing(:failure, started, s, operation, {:error, :outcome_unknown})
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp operation_timing(stage, started, s, operation, result) do
    :telemetry.execute(
      [:mf_exam, :acquisition_ingress, :operation],
      %{start_us: started, duration_us: System.monotonic_time(:microsecond) - started},
      %{
        stage: stage,
        stream: elem(s.key, 1),
        operation: if(is_tuple(operation), do: elem(operation, 0), else: operation),
        outcome: effect_outcome(stage, result),
        cause: effect_cause(result),
        operation_id: s.operation_id,
        connection_id: opaque(s.bind && s.bind.connection),
        attempt_id: opaque(s.attempt && s.attempt.fence)
      }
    )
  end

  defp effect_outcome(_, {:ok, _}), do: :ok
  defp effect_outcome(_, {:ok, _, _}), do: :ok
  defp effect_outcome(_, :ok), do: :ok
  defp effect_outcome(_, :submitted), do: :submitted
  defp effect_outcome(_, {:error, {:not_committed, _}}), do: :refused

  defp effect_outcome(stage, {:error, _}) when stage in [:authorization, :submission],
    do: :refused

  defp effect_outcome(_, _), do: :unknown

  defp effect_cause({:error, {:not_committed, reason}}), do: effect_cause({:error, reason})
  defp effect_cause({:error, {:rollback, :contention, _}}), do: :sql_contention
  defp effect_cause({:error, reason}) when is_atom(reason), do: reason
  defp effect_cause({:error, _}), do: :unknown
  defp effect_cause(_), do: :none

  defp operation_id, do: Integer.to_string(System.unique_integer([:positive, :monotonic]))

  defp opaque(nil), do: nil
  defp opaque(value), do: binary_part(Serialization.sha256(value), 0, 16)

  defp checkpoint_timing(stage, started, s) do
    :telemetry.execute(
      [:mf_exam, :acquisition_ingress, stage],
      %{duration_us: System.monotonic_time(:microsecond) - started},
      %{stream: elem(s.key, 1)}
    )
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
          settled = retire_and_release(%{s | retiring: true})
          {:stop, :normal, %{cancel(s) | retiring: true, gate: settled != :ok}}
      end
    else
      {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = s) do
    result = retire_and_release(s)
    {:stop, :normal, %{cancel(s) | retiring: true, gate: result != :ok}}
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
      case StreamWriter.retire(s.writer, s.attempt.fence, @wait) do
        :ok -> DeviceRootLock.attempt_quiescent(s.context.root_owner, s.attempt.fence)
        {:error, :chunk_changed} -> retire_damaged(s)
        {:error, {:retired_unknown, _}} -> retire_damaged(s)
        _ -> :ok
      end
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

  defp open_reserved(
         _context,
         _bind,
         _name,
         _attempt,
         _spec,
         %{terminal_recorded: true} = prior,
         _deadline
       ) do
    {:ok,
     %{
       receipt: prior.receipt,
       terminal: true,
       terminal_kind: prior.index.terminal,
       reason: prior.index.terminal_reason,
       handoff: nil
     }, nil}
  end

  defp open_reserved(context, bind, name, attempt, spec, prior, deadline) do
    with true <- is_nil(prior) or prior.fence != attempt.fence,
         :ok <- before_open_deadline(deadline),
         opts = [
           owner: self(),
           admit_by: deadline,
           wait_until: now() + @wait,
           fence: attempt.fence,
           stream: spec,
           artifact_dir: AcquisitionManifest.attempt_dir(context, bind.id, name, attempt.fence),
           limits: S.writer_limits(spec),
           root_owner: context.root_owner
         ],
         opts = if(prior, do: Keyword.put(opts, :predecessor, prior), else: opts),
         {:ok, _} <- MedEx.RecordingPlan.preflight(opts),
         :ok <- before_open_deadline(deadline),
         :ok <-
           DeviceRootLock.reserve_attempt(
             context.root_owner,
             bind.id,
             attempt.fence,
             536_870_912,
             120_000,
             :capture,
             deadline
           ),
         {:ok, opts} <- prepare_successor(opts, prior),
         {:ok, %{writer: writer, receipt: receipt}} <-
           open_writer(context, bind, attempt.fence, opts) do
      try do
        {:ok, %{receipt: receipt, handoff: handoff(prior, receipt), terminal: false}, writer}
      catch
        kind, reason ->
          retire_partial_open(writer, attempt.fence, opts[:wait_until], {kind, reason})
      end
    else
      false ->
        {:error, :readmission_required}

      {:error, {:retired_unknown, reason}} = error ->
        if reason not in [
             :root_ownership_lost,
             :root_owner_unavailable,
             :root_owner_required,
             :untrusted_root
           ] do
          :ok =
            DeviceRootLock.attempt_quiescent(context.root_owner, attempt.fence, :retired_unknown)

          :ok = DeviceRootLock.poison(context.root_owner, {bind.id, name})
        end

        error

      error ->
        error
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
    db = Context.effects(context)
    cutoff = Keyword.fetch!(opts, :admit_by)

    event = %{
      key: {bind.id, opts[:stream].stream_id},
      bind: bind,
      attempt: %{fence: fence},
      operation_id: operation_id()
    }

    with {:ok, authorization} <-
           timed(:authorization, event, :open, fn ->
             S.authorize_effect(db, bind, fence, :open, nil, cutoff)
           end),
         :ok <- Postgres.effect_probe(db, authorization.admit_by),
         :ok <- DeviceRootLock.admit_effect(context.root_owner, event.key, authorization),
         :ok <- before_open_deadline(authorization.admit_by),
         :ok <-
           operation_timing(
             :submission,
             System.monotonic_time(:microsecond),
             event,
             :open,
             :submitted
           ),
         {:ok, %{writer: writer, receipt: receipt}} <-
           timed(:physical_commit, event, :open, fn ->
             start_writer(opts, fence, authorization.admit_by)
           end) do
      projection =
        try do
          timed(:projection, event, :open, fn -> S.project_effect(db, authorization, receipt) end)
        catch
          kind, reason -> {:error, {kind, reason}}
        end

      case projection do
        {:ok, _} -> {:ok, %{writer: writer, receipt: receipt}}
        error -> retire_partial_open(writer, fence, opts[:wait_until], error)
      end
    end
  end

  defp start_writer(opts, fence, cutoff) do
    opts = Keyword.put(opts, :admit_by, cutoff)

    case StreamWriter.start_link(opts) do
      {:ok, writer} ->
        case StreamWriter.receipt(writer, fence, max(1, opts[:wait_until] - now())) do
          {:ok, receipt} -> {:ok, %{writer: writer, receipt: receipt}}
          error -> retire_partial_open(writer, fence, opts[:wait_until], error)
        end

      {:error, {:unknown, {:open, writer, _}}} = error when is_pid(writer) ->
        retire_partial_open(writer, fence, opts[:wait_until], error)

      error ->
        error
    end
  end

  defp retire_partial_open(writer, fence, wait_until, failure) do
    LogPrivacy.failure("ingress_partial_open", failure)

    case StreamWriter.retire(writer, fence, max(1, wait_until - now())) do
      :ok -> {:error, {:retired_unknown, :partial_open}}
      {:error, :chunk_changed} -> {:error, {:retired_unknown, :chunk_changed}}
      {:error, {:retired_unknown, reason}} -> {:error, {:retired_unknown, reason}}
      _ -> {:error, {:unknown, :partial_open_retirement}}
    end
  end

  defp prepare_successor(opts, nil), do: {:ok, opts}

  defp prepare_successor(opts, _prior) do
    remaining = opts[:admit_by] - now()

    if remaining > 0 do
      preparation = Keyword.put(opts, :timeout, remaining)

      with {:ok, prepared} <- Storage.prepare_successor(opts[:artifact_dir], preparation),
           do: {:ok, Keyword.put(opts, :predecessor, prepared)}
    else
      {:error, :admission_expired}
    end
  end

  defp quiesce_closed(s) do
    case StreamWriter.retire(s.writer, s.attempt.fence, @wait) do
      :ok -> DeviceRootLock.attempt_quiescent(s.context.root_owner, s.attempt.fence)
      {:error, :chunk_changed} -> retire_damaged(s)
      {:error, {:retired_unknown, _}} -> retire_damaged(s)
      error -> error
    end
  end

  defp retire_and_release(s) do
    with :ok <- retire_writer(s) do
      if s.gate, do: DeviceRootLock.release(s.context.root_owner, s.key), else: :ok
    end
  end

  defp retire_writer(%{writer: nil}), do: :ok

  defp retire_writer(s) do
    if Process.alive?(s.writer) do
      case StreamWriter.retire_with_prefix(s.writer, s.attempt.fence, @wait) do
        {:ok, prefix} -> DeviceRootLock.remember_handoff(s.context.root_owner, s.key, prefix)
        {:error, :chunk_changed} -> throw({:retirement_unknown, retire_damaged(s)})
        {:error, {:retired_unknown, _}} -> throw({:retirement_unknown, retire_damaged(s)})
        error -> throw({:retirement_unknown, error})
      end
    end

    with {:ok, _} <-
           recover_previous(s.context, s.bind.id, elem(s.key, 1), s.spec, [
             %{s.attempt | receipt: Receipt.to_map(s.receipt)}
           ]),
         :ok <- DeviceRootLock.attempt_quiescent(s.context.root_owner, s.attempt.fence) do
      case S.phase(s.context.db, s.bind.id) do
        {:ok, phase}
        when phase in [
               "settlement_pending",
               "finalizing",
               "sealed",
               "verification_blocked",
               "integrity_blocked"
             ] ->
          DeviceRootLock.source_quiescent(s.context.root_owner, s.bind.id)

        _ ->
          # Physical retirement is checked above; retain source authority on an
          # unavailable or nonterminal SQL disposition.
          :ok
      end
    end
  catch
    :throw, {:retirement_unknown, _} ->
      {:error, :prior_effect_not_quiescent}

    :exit, reason ->
      LogPrivacy.failure("ingress_retire", reason, __STACKTRACE__)
      {:error, :prior_effect_not_quiescent}
  end

  defp retire_damaged(s) do
    :ok =
      DeviceRootLock.attempt_quiescent(s.context.root_owner, s.attempt.fence, :retired_unknown)

    :ok = DeviceRootLock.poison(s.context.root_owner, s.key)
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
          File.lstat(Path.join(dir, "00000001.mec4")) == {:error, :enoent} ->
        recover_unpublished(context, id, name, spec, dir, attempt, rest, deadline)

      true ->
        case recover_published(context, id, dir, spec, attempt, deadline) do
          {:error, :missing_identity} when is_nil(attempt.receipt) ->
            recover_unpublished(context, id, name, spec, dir, attempt, rest, deadline)

          result ->
            result
        end
    end
  end

  defp recover_unpublished(context, id, name, spec, dir, attempt, rest, deadline) do
    # A missing identity is not quiescence: an admitted preparation can still
    # own this directory. The SDK read takes its same-VM lock before :enoent.
    with {:error, absence} when absence in [:enoent, :missing_identity] <-
           Storage.recover(dir,
             stream: spec,
             fence: attempt.fence,
             root_owner: context.root_owner,
             timeout: max(1, min(30_000, deadline - System.monotonic_time(:millisecond)))
           ),
         :ok <- AcquisitionRecovery.unpublished_preparation(dir),
         {:ok, _} <-
           S.settlement(Context.effects(context), id, fn tx, current ->
             mark_unpublished_quiescent(tx, current, attempt.fence)
           end),
         :ok <-
           DeviceRootLock.unpublished_quiescent(context.root_owner, {id, name}, attempt.fence) do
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

    cached = DeviceRootLock.handoff(context.root_owner, {id, spec.stream_id}, attempt.fence)
    opts = if cached, do: Keyword.put(opts, :verified_prefix, cached), else: opts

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
        do: DeviceRootLock.gate(context.root_owner, key, deadline),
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
    with :ok <- DeviceRootLock.recover_gate(context.root_owner, key, deadline) do
      result = reconcile_adopted_gate(context, id, name, key, deadline)

      case result do
        :ok ->
          :ok

        {:error, :commit_unknown} ->
          :ok = DeviceRootLock.poison(context.root_owner, key)
          {:error, {:projection_unknown, :commit_unknown}}

        error ->
          :ok = DeviceRootLock.poison(context.root_owner, key)
          error
      end
    end
  end

  defp reconcile_adopted_gate(context, id, name, key, deadline) do
    with {:ok, {spec, history}} <-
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

  defp retire_failed_bind(owned, writer, fence, deadline, error) when is_pid(writer) do
    case retire_partial_open(writer, fence, deadline + @wait, error) do
      {:error, {:retired_unknown, _}} -> retire_damaged(owned)
      _ -> :ok
    end
  end

  defp retire_failed_bind(_, _, _, _, _), do: :ok

  defp bind_open_connection(owner, key, connection, socket) do
    DeviceRootLock.bind_connection(owner, key, connection, socket)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp open_with_gate(s, event, bind, name, digest, socket, deadline) do
    with :ok <- timed(:retirement, event, :open, fn -> retire_writer(s) end),
         :ok <- before_open_deadline(deadline),
         {:ok, {attempt, spec, history}} <- open_reservation(s, bind, name, digest),
         {:ok, prior} <-
           timed(:prefix_confirmation, %{event | attempt: attempt}, :open, fn ->
             recover_previous(s.context, bind.id, name, spec, history, deadline)
           end),
         {:ok, result, writer} <-
           timed(:successor_open, %{event | attempt: attempt}, :open, fn ->
             open_reserved(s.context, bind, name, attempt, spec, prior, deadline)
           end) do
      owned = %{
        s
        | writer: writer,
          bind: bind,
          attempt: attempt,
          spec: spec,
          receipt: result.receipt
      }

      with :ok <- before_open_deadline(deadline),
           :ok <- bind_open_connection(s.context.root_owner, s.key, bind.connection, socket) do
        finish_open(owned, bind, socket, attempt, spec, result, writer)
      else
        error ->
          retire_failed_bind(owned, writer, attempt.fence, deadline, error)

          {:stop, :normal, error, %{owned | retiring: true}}
      end
    else
      {:reservation_refused, error} ->
        operation_timing(
          :failure,
          s.opened_at_us,
          event,
          :open,
          {:error, {:not_committed, error}}
        )

        :ok = DeviceRootLock.release(s.context.root_owner, s.key)
        {:stop, :normal, error, %{s | gate: false, retiring: true, writer: nil}}

      {:error, reason} = error
      when reason in [
             :root_resource_capacity,
             :resource_measurement_changed,
             :invalid_stream,
             :inactive,
             :closure_capacity_exhausted,
             :readmission_required,
             :gate_owner_required
           ] ->
        operation_timing(
          :failure,
          s.opened_at_us,
          event,
          :open,
          {:error, {:not_committed, reason}}
        )

        DeviceRootLock.release(s.context.root_owner, s.key)
        {:stop, :normal, error, %{s | gate: false, retiring: true}}

      error ->
        operation_timing(:failure, s.opened_at_us, event, :open, error)
        {:stop, :normal, error, %{s | gate: true, retiring: true}}
    end
  end

  defp finish_open(s, bind, socket, attempt, spec, result, writer) do
    if s.monitor, do: Process.demonitor(s.monitor, [:flush])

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
        staged: nil,
        first_durable: true
    }

    if result.terminal do
      :ok = DeviceRootLock.release(s.context.root_owner, s.key)
      {:stop, :normal, {:ok, result}, %{next | gate: false}}
    else
      preview_token = AcquisitionWorkflow.register(s.context, bind, spec)
      {:reply, {:ok, result}, %{next | preview_token: preview_token}}
    end
  end
end
