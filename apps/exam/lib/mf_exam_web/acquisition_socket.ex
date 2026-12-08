defmodule MedFabric.ExamWeb.AcquisitionSocket do
  @moduledoc false
  @behaviour WebSock
  alias MedEx.{Receipt, Serialization}
  alias MedEx.Wire.{Credit, FrameV1}
  alias MedFabric.Exam.AcquisitionWire, as: Control
  alias MedFabric.Exam.Context

  alias MedFabric.Domain.Review

  alias MedFabric.Exam.{
    AcquisitionIngress,
    AcquisitionManifest,
    ClockObservations,
    DeviceRootLock,
    LogPrivacy,
    PersistedFrame,
    PreviewGateway
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.{DeviceCommands, MeasurementEvents}

  @ops ~w(hello open_stream open_monitor heartbeat result measurement probe probe_reply anchor status finish_acquisition gap checkpoint finish_stream)
  @gap_keys ~w(id first end first_sequence next_sequence irreversible cause)

  def upgrade(conn, context, principal, kind) do
    WebSockAdapter.upgrade(
      conn,
      __MODULE__,
      %{
        context: context,
        principal: principal,
        kind: kind,
        bind: nil,
        binding: nil,
        writer: nil,
        receipt: nil,
        ledger: nil,
        probe: nil,
        frames: 32,
        bytes: 262_144,
        max_frame_bytes: 0,
        max_payload_bytes: 0,
        max_pending_bytes: 0,
        max_pending_frames: 0,
        operation_id: nil,
        operation_fingerprint: nil,
        monitor_spec: nil,
        preview_token: nil
      },
      max_frame_size: 65_584,
      timeout: 35_000
    )
  end

  def init(state), do: {:ok, state}

  def handle_in({raw, [opcode: :text]}, s) when byte_size(raw) <= 16_384 do
    with {:ok, msg} <- Control.decode(raw, @ops),
         true <- initial?(msg, s) or msg["binding"] == s.binding do
      state = %{s | operation_id: msg["operation_id"]}
      dispatch_text(msg["type"], msg, state, raw)
    else
      failure -> denied(s, "text_decode_or_binding", failure)
    end
  rescue
    error in [ArgumentError, KeyError, FunctionClauseError, MatchError] ->
      denied(s, "text_exception", error, __STACKTRACE__)
  catch
    :exit, reason -> denied(s, "text_exit", reason, __STACKTRACE__)
  end

  def handle_in({raw, [opcode: :binary]}, %{writer: writer} = s)
      when is_pid(writer) and byte_size(raw) <= 65_584 do
    with {:ok, frame} <- FrameV1.decode(raw),
         true <- PersistedFrame.valid?(frame) do
      operation = %{
        id: "frame-#{frame.sequence}-#{frame.first_sample}",
        fingerprint: MedEx.Serialization.sha256(raw),
        bytes: byte_size(raw),
        kind: :frame,
        first_sequence: frame.sequence,
        first_sample: frame.first_sample,
        sequence: frame.sequence + 1,
        sample: frame.first_sample + frame.sample_count
      }

      record(s, operation, {:frame, raw}, byte_size(frame.payload))
    else
      failure -> denied(s, "frame_validation", failure)
    end
  catch
    :exit, reason -> denied(s, "frame_exit", reason, __STACKTRACE__)
  end

  def handle_in({raw, [opcode: :binary]}, %{kind: :monitor, bind: bind, monitor_spec: spec} = s)
      when is_map(bind) do
    with {:ok, frame} <- FrameV1.decode(raw),
         true <-
           frame.stream_number == 3 and byte_size(raw) == 1968 and frame.sample_count == 960 and
             frame.source_epoch == spec.source_epoch do
      if PreviewGateway.registered?(s.preview_token) do
        PreviewGateway.feed(s.preview_token, raw)
        encode_reply("monitor_credit", %{"credit_frames" => 1, "credit_bytes" => 1968}, s)
      else
        recover_connection(s, "monitor_frame", :preview_unavailable)
      end
    else
      failure -> denied(s, "monitor_frame_validation", failure)
    end
  end

  def handle_in(_, s), do: denied(s, "message", :unsupported_message)

  defp initial?(%{"type" => "hello"}, %{bind: nil, kind: kind}), do: kind in [:control, :browser]

  defp initial?(%{"type" => t}, %{bind: nil, kind: kind})
       when t in ["open_stream", "open_monitor"], do: kind in [:stream, :monitor]

  defp initial?(_, _), do: false

  defp dispatch_text(type, msg, state, raw) when type in ["heartbeat", "probe", "probe_reply"],
    do: sample_request(type, state, fn -> dispatch(type, msg, state, raw) end)

  defp dispatch_text(type, msg, state, raw), do: dispatch(type, msg, state, raw)

  defp dispatch("hello", msg, %{bind: nil, kind: kind} = s, _)
       when kind in [:control, :browser] do
    with true <-
           s.principal.kind != :browser or
             (s.principal.encounter == msg["encounter"] and
                s.principal.acquisition == msg["acquisition"] and s.principal.page == msg["boot"]),
         :ok <- reserve_source(s, msg["acquisition"]),
         {:ok, bind} <- submit_source(s, msg),
         :ok <- confirm_source(s, bind) do
      frames =
        min(
          Map.get(msg, "max_credit_frames", 32),
          if(s.principal.kind == :browser, do: 28, else: 32)
        )

      bytes = Map.get(msg, "max_credit_bytes", 262_144)
      binding = wire_binding(bind)
      next = %{s | bind: bind, binding: binding, frames: frames, bytes: bytes}

      reply(
        "admitted",
        %{
          "api_revision" => 3,
          "lease" => bind.lease,
          "credit_frames" => frames,
          "credit_bytes" => bytes,
          "authority_ms" => bind.authority_ms,
          "phase" => bind.phase,
          "stream_numbers" => %{"audio" => 1, "ecg" => 2, "monitor" => 3}
        },
        next
      )
    else
      {:error, {:not_submitted, _}} ->
        recover_connection(s, "hello", :database_unavailable)

      {:error, :commit_unknown} ->
        recover_connection(s, "hello", :database_unavailable)

      {:error, :source_reservation_missing} ->
        recover_connection(s, "hello", :source_reservation_missing)

      failure ->
        denied(s, "hello", failure)
    end
  end

  defp dispatch("open_stream", msg, s, _) when s.kind in [:stream, :browser] do
    with {:ok, bind} <- resolve_bind(s, msg),
         true <- assertions_match?(msg, bind),
         true <- msg["stream"] in ["audio", "ecg"],
         bind = %{bind | connection: S.nonce()},
         {:ok, writer, result} <-
           AcquisitionIngress.open(s.context, bind, msg["stream"], msg["descriptor_ref"]) do
      receipt = result.receipt

      binding =
        Map.merge(wire_binding(bind), %{
          "stream" => msg["stream"],
          "fence" => receipt.fence,
          "journal_id" => receipt.journal_id
        })

      limits = S.writer_limits(receipt)
      frames = min(limits.pending_frames, min(s.frames, Map.get(msg, "max_credit_frames", 32)))
      bytes = min(limits.pending_bytes, min(s.bytes, Map.get(msg, "max_credit_bytes", 262_144)))

      ledger_binding =
        Map.merge(
          binding,
          Map.take(Map.from_struct(receipt), [
            :stream_id,
            :source_epoch,
            :descriptor_ref,
            :fence,
            :journal_id
          ])
        )

      {:ok, ledger} = Credit.new(ledger_binding, frames, bytes)

      ledger = %{
        ledger
        | cursor: {receipt.durable_sequence, receipt.durable_sample},
          receipt: receipt
      }

      next = %{
        s
        | bind: bind,
          binding: binding,
          writer: writer,
          receipt: receipt,
          ledger: ledger,
          frames: frames,
          bytes: bytes
      }

      fields = %{
        "receipt" => Receipt.to_map(receipt),
        "credit_frames" => frames,
        "credit_bytes" => bytes
      }

      fields = if result.handoff, do: Map.put(fields, "handoff", result.handoff), else: fields

      if result.terminal,
        do:
          reply(
            "stream_closed",
            Map.merge(fields, %{
              "terminal" => to_string(result.terminal_kind),
              "reason" => result.reason,
              "credit_frames" => 0,
              "credit_bytes" => 0
            }),
            %{next | writer: nil}
          ),
        else: reply("durable", fields, next)
    else
      {:error, reason}
      when reason in [
             :database_unavailable,
             :commit_unknown,
             :prior_effect_not_quiescent,
             :resource_measurement_changed,
             :ingress_outcome_unknown,
             :readmission_required,
             :effect_in_flight
           ] ->
        recover_connection(s, "open_stream", reason)

      {:error, {:rollback, :contention, _}} = failure ->
        recover_connection(s, "open_stream", failure)

      failure ->
        denied(s, "open_stream", failure)
    end
  end

  defp dispatch("open_monitor", msg, %{kind: :monitor} = s, _) do
    with {:ok, bind} <- resolve_bind(s, msg),
         true <- assertions_match?(msg, bind),
         {:ok, spec} <-
           monitor_source(Context.reads(s.context), bind),
         bind = %{bind | connection: S.nonce()},
         {:ok, token} <- PreviewGateway.register(s.context, bind, spec, self()) do
      reply("monitor_credit", %{"credit_frames" => 1, "credit_bytes" => 1968}, %{
        s
        | bind: bind,
          binding: Map.put(wire_binding(bind), "stream", "monitor"),
          monitor_spec: spec,
          preview_token: token
      })
    else
      {:error, {:not_submitted, _}} ->
        recover_connection(s, "open_monitor", :database_unavailable)

      failure ->
        denied(s, "open_monitor", failure)
    end
  end

  defp dispatch("gap", msg, %{writer: writer} = s, raw) when is_pid(writer) do
    with true <- Credit.stats(s.ledger).outstanding_frames == 0,
         true <- msg["operation_id"] == "gap-" <> msg["id"],
         {:ok, sequence} <- Review.counter(msg["next_sequence"]),
         {:ok, sample} <- Review.counter(msg["end"]),
         {:ok, first_sequence} <- Review.counter(msg["first_sequence"]),
         {:ok, first_sample} <- Review.counter(msg["first"]),
         true <- PersistedFrame.gap?(first_sequence, sequence, first_sample, sample) do
      fields = Map.take(msg, @gap_keys)

      operation = %{
        id: "gap-" <> msg["id"],
        fingerprint: MedEx.Serialization.sha256(MedEx.CanonicalJSON.encode(fields)),
        bytes: byte_size(raw),
        kind: :gap,
        first_sequence: first_sequence,
        first_sample: first_sample,
        sequence: sequence,
        sample: sample
      }

      record(s, operation, {:gap, fields})
    else
      failure -> denied(s, "gap", failure)
    end
  end

  defp dispatch("checkpoint", _, %{writer: writer} = s, _) when is_pid(writer), do: checkpoint(s)

  defp dispatch("finish_stream", msg, %{writer: writer} = s, _) when is_pid(writer) do
    if Credit.stats(s.ledger).outstanding_frames == 0 do
      case call_writer(
             writer,
             {:finish, msg["sequence"], msg["sample"], msg["interruption"]}
           ) do
        {:ok, %{terminal: true, receipt: receipt, terminal_kind: terminal, reason: reason}} ->
          reply(
            "stream_closed",
            %{
              "receipt" => Receipt.to_map(receipt),
              "terminal" => to_string(terminal),
              "reason" => reason,
              "credit_frames" => 0,
              "credit_bytes" => 0
            },
            %{s | writer: nil, receipt: receipt}
          )

        {:error, :outcome_unknown} ->
          recover_connection(s, "finish_stream", :outcome_unknown)

        failure ->
          denied(s, "finish_stream", failure)
      end
    else
      reply("refused", %{"reason" => "durable_drain_required", "retry" => true}, s)
    end
  end

  defp dispatch("finish_acquisition", msg, s, _) do
    case AcquisitionManifest.finish(s.context, s.bind, Map.take(msg, ["count", "digest"])) do
      {:ok, %{phase: "sealed", digest: digest, disposition: disposition}} ->
        MedFabric.Exam.announce(s.bind.encounter, s.context)
        reply("sealed", %{"digest" => digest, "disposition" => disposition}, s, :acquisition)

      {:ok, %{phase: phase} = status}
      when phase in [
             "settlement_pending",
             "finalizing",
             "verification_blocked",
             "integrity_blocked"
           ] ->
        fields =
          if phase in ["verification_blocked", "integrity_blocked"],
            do: %{"reason" => status.reason},
            else: %{}

        reply(phase, fields, s, :acquisition)

      {:error, :inventory_pending} ->
        reply("inventory_pending", %{}, s)

      {:error, {:not_submitted, _}} ->
        recover_connection(s, "finish_acquisition", :database_unavailable)

      failure ->
        denied(s, "finish_acquisition", failure)
    end
  end

  defp dispatch("heartbeat", msg, s, _) do
    started = System.monotonic_time(:millisecond)
    deadline = started + 2_000
    retry = MedFabric.Store.ControlRetry

    with {:ok, status} <-
           retry.run(:renewal, deadline, fn ->
             S.heartbeat(Context.urgent(s.context), s.bind, msg["nonce"],
               timeout: remaining(deadline)
             )
           end),
         poll_deadline = min(deadline, started + status.remaining_ms),
         {:ok, command} <-
           retry.run(:command_poll, poll_deadline, fn ->
             command_poll(s, msg["nonce"], poll_deadline)
           end),
         true <- System.monotonic_time(:millisecond) < poll_deadline do
      elapsed = System.monotonic_time(:millisecond) - started

      reply(
        command["type"],
        Map.merge(Map.drop(command, ["type"]), %{
          "stop_requested" => status.stop_requested,
          "remaining_ms" => max(0, min(status.remaining_ms - elapsed, command["remaining_ms"]))
        }),
        s,
        :stream,
        poll_deadline
      )
    else
      false ->
        recover_connection(s, "heartbeat", :authority_ended)

      {:error, {:control_deadline, _}} ->
        recover_connection(s, "heartbeat", :authority_ended)

      {:error, {:not_submitted, _}} ->
        recover_connection(s, "heartbeat", :database_unavailable)

      {:error, {:rollback, :contention, _}} = failure ->
        recover_connection(s, "heartbeat", failure)

      failure ->
        denied(s, "heartbeat", failure)
    end
  end

  defp dispatch("measurement", msg, %{principal: %{kind: :device}} = s, _) do
    case MeasurementEvents.put(s.context.db, s.bind, msg["event"]) do
      {:ok, result} ->
        reply("durable", %{"event_id" => result.event_id, "fingerprint" => result.fingerprint}, s)

      {:error, {:not_submitted, _}} ->
        recover_connection(s, "measurement", :database_unavailable)

      failure ->
        denied(s, "measurement", failure)
    end
  end

  defp dispatch("result", msg, %{principal: %{kind: :device}} = s, _) do
    result = Map.drop(msg, ["schema", "type", "binding", "operation_id"])

    case DeviceCommands.result(s.context.db, s.bind, result) do
      {:ok, :ok} -> reply("result_saved", %{}, s)
      {:error, {:not_submitted, _}} -> recover_connection(s, "result", :database_unavailable)
      failure -> denied(s, "result", failure)
    end
  end

  defp dispatch("probe", msg, %{principal: %{kind: :device}} = s, _) do
    id = S.nonce()

    reply("probe", %{"id" => id, "stream" => msg["stream"]}, %{
      s
      | probe: {id, msg["stream"], ClockObservations.now()}
    })
  end

  defp dispatch("probe_reply", msg, %{probe: {id, name, h1}} = s, _) do
    if msg["id"] == id do
      fact = %{
        "stream" => name,
        "h1" => to_string(h1),
        "h4" => to_string(ClockObservations.now()),
        "d2" => msg["d2"],
        "d3" => msg["d3"],
        "host_generation" => ClockObservations.host_generation()
      }

      save_fact(s, "probe", fact)
    else
      denied(s, "probe_reply", :probe_mismatch)
    end
  end

  defp dispatch(type, msg, s, _) when type in ["anchor", "status"] do
    if type != "anchor" or
         (s.principal.kind == :device and msg["method"] == "fixture_acquisition_tick"),
       do: save_fact(s, type, Map.drop(msg, ["schema", "type", "binding", "operation_id"])),
       else: denied(s, "anchor", :unsupported_anchor)
  end

  defp dispatch(_, _, s, _), do: denied(s, "dispatch", :unexpected_operation)

  # Only the originating admission result may abandon its pre-effect charge.
  # A reservation refusal or failure after a committed admission is not that result.
  defp submit_source(s, msg) do
    case S.admit_result(s.context.db, s.principal, msg) do
      {:error, {:rejected, reason}} ->
        with :ok <- DeviceRootLock.abandon_source(s.context.root_owner, msg["acquisition"]),
             do: {:error, reason}

      # Only the pinned pool's exact no-holder refusal permits the originating
      # caller to undo this provisional charge. The generic before-callback
      # marker is not native checkout/transaction retirement proof.
      {:error, {:not_submitted, :checkout_refused}} ->
        with :ok <- DeviceRootLock.abandon_source(s.context.root_owner, msg["acquisition"]),
             do: {:error, {:not_submitted, :unavailable}}

      {:error, {:not_submitted, _}} ->
        {:error, :commit_unknown}

      {:error, {:rollback, _, _}} = error ->
        with :ok <- DeviceRootLock.abandon_source(s.context.root_owner, msg["acquisition"]),
             do: error

      result ->
        result
    end
  end

  defp confirm_source(s, %{phase: "capturing"} = bind),
    do: DeviceRootLock.confirm_source(s.context.root_owner, bind)

  defp confirm_source(s, bind),
    do: DeviceRootLock.abandon_source(s.context.root_owner, bind.id)

  defp reserve_source(s, id) do
    case S.phase(s.context.db, id) do
      {:ok, phase}
      when phase in [
             "settlement_pending",
             "finalizing",
             "sealed",
             "verification_blocked",
             "integrity_blocked"
           ] ->
        :ok

      _ ->
        DeviceRootLock.admit_source(s.context.root_owner, id, self())
    end
  end

  defp remaining(deadline), do: max(1, deadline - System.monotonic_time(:millisecond))

  defp command_poll(%{principal: %{kind: :device}} = s, nonce, deadline),
    do:
      DeviceCommands.poll(Context.urgent(s.context), s.bind, nonce, timeout: remaining(deadline))

  defp command_poll(s, nonce, _deadline),
    do:
      {:ok,
       %{
         "type" => "heartbeat_reply",
         "nonce" => nonce,
         "boot" => s.bind.boot,
         "generation" => to_string(s.bind.generation),
         "remaining_ms" => 30_000
       }}

  defp save_fact(s, type, body) do
    case S.record_fact(s.context.db, s.bind, type, body) do
      {:ok, :ok} ->
        reply("recorded", %{}, %{s | probe: nil})

      {:error, {:not_submitted, _}} ->
        recover_connection(s, "save_fact_#{type}", :database_unavailable)

      failure ->
        denied(s, "save_fact_#{type}", failure)
    end
  end

  defp record(s, operation, request, payload_bytes \\ 0) do
    next = %{
      s
      | operation_id: operation.id,
        operation_fingerprint: operation.fingerprint,
        max_frame_bytes: max(s.max_frame_bytes, operation.bytes),
        max_payload_bytes: max(s.max_payload_bytes, payload_bytes)
    }

    if operation.kind == :frame and operation.sequence <= s.receipt.durable_sequence and
         operation.sample <= s.receipt.durable_sample do
      # Already covered transport retries still pass the SDK semantic fingerprint
      # check. They consume no new outstanding operation and cannot refund credit.
      record_reply(next, operation, request)
    else
      case Credit.reserve(s.ledger, s.ledger.binding, operation) do
        {:ok, _ledger, :duplicate} ->
          {:ok, s}

        {:ok, ledger, :new} ->
          record_reply(measure_bounds(%{next | ledger: ledger}), operation, request)

        {:error, :conflicting_operation} ->
          record_reply(next, operation, request)

        failure ->
          denied(s, "credit_#{operation.kind}", failure)
      end
    end
  end

  defp measure_bounds(s) do
    stats = Credit.stats(s.ledger)

    next = %{
      s
      | max_pending_bytes: max(s.max_pending_bytes, stats.outstanding_bytes),
        max_pending_frames: max(s.max_pending_frames, stats.outstanding_frames)
    }

    :telemetry.execute(
      [:mf_exam, :acquisition_ingress, :bounds],
      Map.take(next, [
        :max_frame_bytes,
        :max_payload_bytes,
        :max_pending_bytes,
        :max_pending_frames
      ]),
      %{stream: s.binding["stream"]}
    )

    next
  end

  defp checkpoint(s) do
    case call_writer(s.writer, :checkpoint) do
      {:ok, %{receipt: receipt}} -> durable_reply(s, receipt)
      {:error, :outcome_unknown} -> recover_connection(s, "checkpoint", :outcome_unknown)
      failure -> denied(s, "checkpoint", failure)
    end
  end

  defp durable_reply(s, receipt) do
    with :ok <- Receipt.observe(s.receipt, receipt),
         {:ok, ledger, _} <- Credit.acknowledge(s.ledger, s.ledger.binding, receipt) do
      fields = %{"receipt" => Receipt.to_map(receipt)}

      fields =
        if is_binary(s.operation_id) and String.starts_with?(s.operation_id, "gap-"),
          do: Map.put(fields, "fingerprint", s.operation_fingerprint),
          else: fields

      reply("durable", fields, %{
        s
        | ledger: ledger,
          receipt: receipt
      })
    else
      failure -> denied(s, "durable_reply", failure)
    end
  end

  # A timer notification sent by the serial ingress can remain queued while
  # GenServer.call returns a newer receipt from that same connection. Such
  # notifications must not regress the ledger or publish another durable reply.
  def handle_info(
        {:acquisition_durable, connection, %Receipt{journal_generation: generation} = receipt},
        %{bind: %{connection: connection}, receipt: %Receipt{} = current} = s
      )
      when generation <= current.journal_generation do
    case Receipt.observe(receipt, current) do
      :ok -> {:ok, s}
      failure -> denied(s, "queued_receipt", failure)
    end
  end

  def handle_info(
        {:acquisition_durable, connection, receipt},
        %{bind: %{connection: connection}} = s
      ),
      do: durable_reply(%{s | operation_id: nil, operation_fingerprint: nil}, receipt)

  def handle_info({:acquisition_failed, connection}, %{bind: %{connection: connection}} = s),
    do: recover_connection(s, "ingress_notification", :outcome_unknown)

  def handle_info(_, s), do: {:ok, s}

  def terminate(_, s) do
    if s.bind && s.binding && s.binding["stream"],
      do:
        DeviceRootLock.invalidate_connection(
          s.context.root_owner,
          {s.bind.id, s.binding["stream"]}
        )

    if s.preview_token, do: PreviewGateway.unregister(s.preview_token)
    if s.bind && s.kind in [:control, :browser], do: S.disconnected(s.context.db, s.bind)
    :ok
  end

  defp resolve_bind(%{bind: bind}, _) when is_map(bind), do: {:ok, bind}

  defp resolve_bind(s, %{"binding" => b, "lease" => lease}) do
    with {:ok, generation} <- Review.counter(b["generation"]),
         true <- generation in 1..0x7FFFFFFFFFFFFFFF,
         true <- is_binary(lease) do
      bind = %{
        id: b["acquisition"],
        profile: b["profile"],
        generation: generation,
        connection: b["connection"],
        lease: lease,
        principal: s.principal.id,
        source_kind: s.principal.kind,
        browser_session: Map.get(s.principal, :session)
      }

      S.status_scoped(Context.reads(s.context), bind, fn _, current ->
        Map.merge(bind, %{encounter: current.encounter, boot: current.boot})
      end)
    else
      _ -> {:error, :invalid_binding}
    end
  end

  defp resolve_bind(_, _), do: {:error, :invalid_binding}

  defp assertions_match?(msg, bind),
    do:
      (not Map.has_key?(msg, "acquisition") or msg["acquisition"] == bind.id) and
        (not Map.has_key?(msg, "generation") or msg["generation"] == to_string(bind.generation))

  defp wire_binding(bind),
    do: %{
      "acquisition" => bind.id,
      "profile" => bind.profile,
      "generation" => to_string(bind.generation),
      "connection" => bind.connection
    }

  defp monitor_source(db, bind) do
    S.scoped(db, bind, fn tx, current ->
      unless current.state == "capturing" and current.profile == "paired_exam",
        do: S.abort(tx, :inactive)

      {:ok, spec} = Serialization.stream_spec(current.descriptors["audio"])
      spec
    end)
  end

  defp reply(type, fields, s, scope \\ :stream, deadline \\ nil) do
    started = System.monotonic_time(:millisecond)
    # This check prevents deliberate submission to a known obsolete binding. A
    # reply already in flight remains historical truth; clients match incarnation.
    # Manifest sealing reacquires retired stream gates while proving quiescence,
    # so its acquisition-scoped reply relies on the current database binding.
    with true <- is_nil(deadline) or started < deadline,
         true <- active_stream?(scope, s),
         {:ok, :current} <-
           sample_request(:reply_authority, s, fn -> reply_authority(scope, type, s, deadline) end),
         true <- active_stream?(scope, s),
         true <- is_nil(deadline) or System.monotonic_time(:millisecond) < deadline do
      fields =
        if deadline && is_integer(fields["remaining_ms"]),
          do:
            Map.update!(
              fields,
              "remaining_ms",
              &max(0, &1 - (System.monotonic_time(:millisecond) - started))
            ),
          else: fields

      encode_reply(type, fields, s)
    else
      {:error, {:not_submitted, _}} ->
        recover_connection(s, "reply_authority_#{type}", :database_unavailable)

      {:error, {:rollback, :contention, _}} = failure ->
        recover_connection(s, "reply_authority_#{type}", failure)

      failure ->
        denied(s, "reply_authority_#{type}", failure)
    end
  end

  defp active_stream?(:acquisition, _s), do: true

  # Preview registers this socket with its own gateway. Only durable writers
  # bind a connection under the root's per-stream effect gate.
  defp active_stream?(_, %{kind: :monitor, preview_token: token}) when is_reference(token),
    do: true

  defp active_stream?(_, %{binding: %{"stream" => stream}} = s) when not is_nil(stream) do
    DeviceRootLock.current_connection?(
      s.context.root_owner,
      {s.bind.id, stream},
      s.binding["connection"]
    )
  end

  defp active_stream?(_, _), do: true

  defp reply_authority(scope, type, s, deadline) do
    opts = if deadline, do: [timeout: remaining(deadline)], else: []

    db =
      if s.binding && s.binding["stream"],
        do: Context.effects(s.context),
        else: Context.urgent(s.context)

    if scope == :acquisition or type in ["admitted", "stream_closed"],
      do: S.status_scoped(db, s.bind, fn _, _ -> :current end, :share, opts),
      else: S.scoped(db, s.bind, fn _, _ -> :current end, :share, opts)
  end

  defp encode_reply(type, fields, s) do
    fields = Map.put(fields, "binding", s.binding)

    fields =
      if is_binary(s.operation_id),
        do: Map.put(fields, "operation_id", s.operation_id),
        else: fields

    case Control.encode(type, fields) do
      {:ok, bytes} -> {:push, {:text, bytes}, s}
      failure -> denied(s, "encode_reply_#{type}", failure)
    end
  end

  defp sample_request(stage, s, fun) do
    if :erlang.phash2(s.operation_id, 64) == 0 do
      started = System.monotonic_time(:microsecond)
      result = fun.()

      :telemetry.execute(
        [:mf_exam, :acquisition_ingress, :request_timing],
        %{duration_us: System.monotonic_time(:microsecond) - started},
        %{stage: stage, stream: (s.binding && s.binding["stream"]) || "control"}
      )

      result
    else
      fun.()
    end
  end

  defp call_writer(writer, operation) do
    AcquisitionIngress.call(writer, operation)
  catch
    :exit, reason ->
      LogPrivacy.failure("ingress_call", reason, __STACKTRACE__)
      {:error, :outcome_unknown}
  end

  defp recover_connection(s, stage, reason) do
    socket_failure(s, "reconcile_#{stage}", reason, [])
    {:stop, :normal, {1011, "reconcile_required"}, s}
  end

  defp denied(s, stage, reason, stacktrace \\ []) do
    socket_failure(s, "deny_#{stage}", reason, stacktrace)
    {:stop, :normal, 1008, {:text, "acquisition_request_denied"}, s}
  end

  defp socket_failure(s, stage, reason, stacktrace) do
    stream = (Map.get(s, :binding) || %{})["stream"]
    stream = if stream in ~w(audio ecg monitor), do: stream, else: "none"
    role = Map.get(s, :kind, :unknown)
    LogPrivacy.failure("socket_#{stage} role=#{role} stream=#{stream}", reason, stacktrace)
  end

  defp record_reply(s, operation, request) do
    case call_writer(s.writer, request) do
      {:ok, %{staged: _}} ->
        stats = Credit.stats(s.ledger)

        if stats.available_frames == 0 or stats.available_bytes == 0,
          do: checkpoint(%{s | operation_id: nil, operation_fingerprint: nil}),
          else: {:ok, s}

      {:ok, %{receipt: receipt}} ->
        state =
          if match?({:gap, _}, request),
            do: s,
            else: %{s | operation_id: nil, operation_fingerprint: nil}

        durable_reply(state, receipt)

      {:error, {:not_committed, reason}} ->
        refuse_operation(s, operation, request, reason)

      failure ->
        recover_connection(s, "record_#{operation.kind}", failure)
    end
  end

  defp refuse_operation(s, operation, request, reason) do
    socket_failure(s, "refuse_#{operation.kind}", reason, [])
    field = if match?({:frame, _}, request), do: "transport_sha256", else: "fingerprint"

    fields = %{
      "binding" => s.binding,
      "operation_id" => operation.id,
      field => operation.fingerprint,
      "reason" => inspect(reason, limit: 4, printable_limit: 128),
      "retry" => false
    }

    case Control.encode("refused", fields) do
      {:ok, bytes} -> {:stop, :normal, 1008, {:text, bytes}, s}
      failure -> denied(s, "encode_refusal", failure)
    end
  end
end
