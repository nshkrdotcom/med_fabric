defmodule MedFabric.Handheld.Paired do
  @moduledoc "Reference peripheral acquisition runs independently of server connectivity."
  alias MedEx.{Receipt, Serialization, StreamCursor, StreamSpec}
  alias MedEx.Wire.{Credit, FrameV1}

  alias MedFabric.Handheld.{
    DeviceControl,
    Monitor,
    ReferencePeripheral,
    Session,
    Spool,
    Transport,
    Wire
  }

  alias MedFabric.Handheld.Spool.Plan

  def sources(c) do
    for {n, s} <- [{"audio", 1}, {"ecg", 2}], into: %{} do
      p = ReferencePeripheral.new(s, c["seed"] + s, c["variant"] == true)
      {p, cap, []} = ReferencePeripheral.transact(p, "capabilities")
      encoding = if cap["encoding"] == "s24le", do: :s24le, else: :s16le

      channels = source_channels(n, s, cap["channels"])
      samples = source_frame_samples(c["variant"], s)

      spec = %StreamSpec{
        source_ref: c["device"],
        acquisition_id: c["acquisition"],
        boot_id: Map.fetch!(c, "boot"),
        stream_id: n,
        source_epoch: 0,
        descriptor_ref: String.duplicate("0", 64),
        modality: if(s == 1, do: "medex:diagnostic_audio", else: "medex:ecg"),
        encoding: encoding,
        channels: channels,
        sample_rate: List.to_tuple(cap["sample_rate"]),
        clock: %{
          domain_id: n,
          boot_id: "rdp-" <> to_string(p.boot),
          generation: 0,
          tick_rate: {cap["tick_rate"], 1},
          uncertainty_ticks: 48
        },
        source_processing: [%{name: "simulated_rdp1", origin: :claimed, value: true}],
        capabilities: %{
          encodings: [encoding],
          max_frame_samples: samples,
          max_payload_bytes:
            samples * length(channels) *
              if(encoding == :s24le, do: 3, else: 2),
          replay: :durable_spool,
          commands: []
        }
      }

      spec = %{spec | descriptor_ref: Serialization.descriptor_ref(spec)}
      :ok = StreamSpec.validate(spec)
      {n, {p, spec}}
    end
  end

  defp source_channels(name, stream, count) do
    for i <- 1..count, do: source_channel(name, stream, i)
  end

  defp source_channel(name, stream, i) do
    calibration =
      if stream == 2,
        do: %{zero: 0, scale_num: 1, scale_den: 1, reference: "synthetic_adc_1uV"},
        else: :unknown

    %{
      id: to_string(i),
      label: name <> " " <> to_string(i),
      unit: if(stream == 2, do: "uV", else: :unknown),
      calibration: calibration
    }
  end

  defp source_frame_samples(variant, _) when variant not in [nil, false], do: 4
  defp source_frame_samples(_, 1), do: 960
  defp source_frame_samples(_, _), do: 25

  def produce(c, spool, monitor, hub, n, {peripheral, spec}) do
    cursor = cursor(c, n)

    if !cursor["done"] do
      {p, _res, []} =
        ReferencePeripheral.transact(peripheral, "start", %{
          "profile" => "reference",
          "acquisition" => c["acquisition"]
        })

      p = %{p | first: cursor["sample"], seq: cursor["sequence"]}
      source = %{config: c, spool: spool, monitor: monitor, hub: hub, name: n, spec: spec}
      loop(source, p, [])
    end
  end

  defp loop(%{config: c, hub: hub, name: name, spec: spec} = source, peripheral, pending) do
    {rn, rd} = spec.sample_rate
    target = div((c["seconds"] || 60) * rn, rd)
    stop = :ets.member(hub, :stop) or not production_authorized?(hub)
    reset = source_reset?(c, name, peripheral)

    if peripheral.first >= target or stop or reset do
      stop_source(source, peripheral, pending, reset)
    else
      capture_frame(source, peripheral, target, pending)
    end
  end

  defp stop_source(%{spool: spool, name: name} = source, peripheral, pending, reset) do
    case flush_pending(source, pending) do
      :ok ->
        {_, result, []} = ReferencePeripheral.transact(peripheral, "stop")

        :ok =
          Spool.finish_source(
            spool,
            name,
            String.to_integer(result["sequence"]),
            String.to_integer(result["sample"]),
            cond do
              reset -> "source_reset"
              not production_authorized?(source.hub) -> "authority_expired"
              true -> stop_reason(source.hub)
            end
          )

      {:error, :spool_full} ->
        stop_on_full_spool(source, peripheral)
    end
  end

  defp stop_on_full_spool(%{spool: spool, hub: hub, name: name}, produced) do
    :ets.insert(hub, [{:stop, true}, {:stop_reason, "spool_full"}])
    :ok = Spool.finish_source(spool, name, produced.seq, produced.first, "spool_full")
  end

  defp stop_reason(hub) do
    case :ets.lookup(hub, :stop_reason) do
      [{:stop_reason, reason}] -> reason
      _ -> nil
    end
  end

  defp source_reset?(c, n, p) do
    if c["reset"] == true and n == "ecg" and p.seq == 3 do
      rebooted = ReferencePeripheral.new(p.source, p.boot + 1)
      {_, discovery, []} = ReferencePeripheral.transact(rebooted, "state")
      discovery["boot"] != to_string(p.boot) and discovery["sequence"] == "0"
    else
      false
    end
  end

  defp capture_frame(source, peripheral, target, pending) do
    %{config: c, name: name, spec: spec} = source
    wait_for_sample(c, name, peripheral.first, spec.sample_rate, source.hub)

    if production_authorized?(source.hub) and not :ets.member(source.hub, :stop),
      do: capture_ready(source, peripheral, target, pending),
      else: stop_source(source, peripheral, pending, false)
  end

  defp capture_ready(source, peripheral, target, pending) do
    %{config: c, name: name, spec: spec} = source
    {rn, rd} = spec.sample_rate
    step = frame_step(c, name)
    gap = name == "audio" and c["gap"] in [true, 3] and peripheral.seq == 2
    count = min(if(gap, do: 100, else: step), target - peripheral.first)
    tick = 8_640_000 + div(peripheral.first * 48_000_000 * rd, rn)
    {next, packet} = ReferencePeripheral.emit(peripheral, count, tick, c["seed"])
    frame = decode_frame(peripheral, packet, count)
    {:ok, raw} = FrameV1.encode(frame)

    {next, record} =
      if gap,
        do: lost_frame(c, peripheral, next, step, target, spec.sample_rate),
        else: {next, raw}

    if gap do
      with :ok <- flush_pending(source, pending),
           :ok <- flush_pending(source, [{peripheral.seq, record, next.seq, next.first}]) do
        loop(source, next, [])
      else
        {:error, :spool_full} -> stop_on_full_spool(source, next)
      end
    else
      pending = [{peripheral.seq, record, next.seq, next.first} | pending]
      buffer_frames(source, next, pending, false, target)
    end
  end

  defp buffer_frames(%{config: c, name: name} = source, next, pending, gap, target) do
    batch_size = if name == "audio" and c["variant"] != true, do: 5, else: 1
    persist_stride = if name == "audio", do: 50, else: 10
    persist = rem(next.seq, persist_stride) == 0

    if gap or next.first >= target or length(pending) >= batch_size or persist do
      flush_frames(source, next, pending, persist)
    else
      loop(source, next, pending)
    end
  end

  defp flush_frames(%{spool: spool, name: name} = source, next, pending, persist) do
    case flush_pending(source, pending) do
      :ok ->
        if persist, do: :ok = Spool.persist_watermark(spool, name)
        loop(source, next, [])

      {:error, :spool_full} ->
        stop_on_full_spool(source, next)
    end
  end

  defp flush_pending(_, []), do: :ok

  defp flush_pending(source, pending) do
    batch = Enum.reverse(pending)

    with :ok <-
           Spool.put_batch_and_advance(
             source.spool,
             source.config["spool"],
             source.name,
             batch
           ) do
      if source.name == "audio" do
        DeviceControl.batch_committed(source.hub, source.spec, batch)
      end

      if source.name == "audio" and source.spec.encoding == :s16le do
        Monitor.offer(source.monitor, source.hub, batch)
      end

      :ok
    end
  end

  defp wait_for_sample(c, n, first, {rn, rd}, hub) do
    delta = div(first * 1_000_000 * rd, rn)

    # The fixture oscillator has an explicit origin, fixed rate perturbation
    # and acquisition ticks.
    planned = c["origin_mono_us"] + div(delta * (1_000_000 + ppm(n)), 1_000_000)
    delay = planned - System.monotonic_time(:microsecond)

    if delay > 0 do
      deadline = production_deadline(hub) || System.monotonic_time(:millisecond)
      wait = min(div(delay, 1000), max(0, deadline - System.monotonic_time(:millisecond)))
      if wait > 0, do: Process.sleep(wait)
    end
  end

  defp frame_step(c, n) do
    cond do
      c["variant"] -> 4
      n == "audio" -> 960
      true -> 25
    end
  end

  defp decode_frame(p, packet, count) do
    event = ReferencePeripheral.fragmented(packet)

    true =
      event.boot == p.boot and event.source == p.source and event.sequence == p.seq and
        event.sample_count == count and event.first_sample == p.first

    %FrameV1{
      stream_number: p.source,
      source_epoch: 0,
      config_epoch: event.config_epoch,
      sequence: event.sequence,
      first_sample: event.first_sample,
      sample_count: count,
      payload: event.payload
    }
  end

  defp lost_frame(c, p, next, step, target, {rn, rd}) do
    # Evict the unavailable packets, then use a CRC-verified packet to
    # establish the first sample and sequence after the loss.
    count = if c["gap"] == 3, do: 3, else: 1

    lost =
      Enum.reduce(2..count//1, next, fn _, peripheral ->
        tick = 8_640_000 + div(peripheral.first * 48_000_000 * rd, rn)
        {advanced, _} = ReferencePeripheral.emit(peripheral, 100, tick, c["seed"])
        advanced
      end)

    history = Map.drop(lost.history, Enum.to_list(p.seq..(lost.seq - 1)))
    lost = %{lost | history: history}

    {lost, %{"state" => "unavailable"}, []} =
      ReferencePeripheral.transact(lost, "replay", %{"first" => p.seq, "next" => lost.seq})

    next_tick = 8_640_000 + div(lost.first * 48_000_000 * rd, rn)

    {_, witness} =
      ReferencePeripheral.emit(lost, min(step, target - lost.first), next_tick, c["seed"])

    boundary = ReferencePeripheral.fragmented(witness)
    true = boundary.boot == p.boot and boundary.sequence == lost.seq

    {lost,
     MedEx.CanonicalJSON.encode(%{
       "id" => "loss-" <> to_string(p.seq),
       "irreversible" => true,
       "cause" => "reference_buffer_exhausted",
       "first" => to_string(p.first),
       "end" => to_string(boundary.first_sample),
       "first_sequence" => to_string(p.seq),
       "next_sequence" => to_string(boundary.sequence)
     })}
  end

  def device_us(c, n),
    do:
      max(
        0,
        180_000 +
          div(
            (System.monotonic_time(:microsecond) - c["origin_mono_us"]) * 1_000_000,
            1_000_000 + ppm(n)
          )
      )

  defp ppm("audio"), do: 35
  defp ppm("ecg"), do: -40

  def cursor(c, n),
    do:
      Spool.read_json(Path.join([c["spool"], n, "source.json"]), %{
        "sequence" => 0,
        "sample" => 0,
        "done" => false
      })

  @doc """
  Retain the actual verified local tail. A restarted physical source cannot
  establish continuous capture.
  """
  def interrupt_after_restart(_config, spool, name, spec) do
    with :ok <- Spool.register(spool, spec),
         %{"sequence" => sequence, "sample" => sample, "done" => done} <-
           Spool.watermark(spool, name) do
      if done, do: :ok, else: Spool.finish_source(spool, name, sequence, sample, "source_reset")
    end
  end

  def upload(config, spool, admission, name, spec, open_deadline) do
    control = %{hub: config["hub"], control_binding: admission["binding"]}

    with :ok <- authority(control),
         {:ok, _} <- Transport.remaining(open_deadline),
         {:ok, socket} <- Transport.connect(config, "stream", open_deadline) do
      try do
        with :ok <- authority(control),
             {:ok, reply} <- open_stream(socket, admission, name, spec, open_deadline) do
          open_and_stream(socket, config, spool, admission, name, spec, reply, open_deadline)
        else
          {:error, reason} -> {:error, {:stream_open, reason}}
        end
      after
        Transport.close(socket)
      end
    else
      {:error, reason} -> {:error, {:stream_open, reason}}
    end
  end

  defp open_stream(socket, admission, name, spec, deadline) do
    fields = %{
      "binding" => admission["binding"],
      "lease" => admission["lease"],
      "acquisition" => admission["binding"]["acquisition"],
      "generation" => admission["binding"]["generation"],
      "stream" => name,
      "descriptor_ref" => spec.descriptor_ref,
      "max_credit_frames" => admission["credit_frames"],
      "max_credit_bytes" => admission["credit_bytes"]
    }

    Transport.request_until(socket, "open_stream", fields, deadline)
  end

  @doc false
  def activate_open(spool, name, spec, reply, control, deadline) do
    with :ok <-
           Session.validate_open_reply(
             control.hub,
             control.control_binding,
             deadline,
             reply,
             System.monotonic_time(:millisecond)
           ),
         do: Spool.activate(spool, name, spec, reply)
  end

  defp open_and_stream(socket, config, spool, admission, name, spec, reply, deadline) do
    control = %{hub: config["hub"], control_binding: admission["binding"]}

    with {:ok, receipt} <- activate_open(spool, name, spec, reply, control, deadline),
         {:ok, cursor} <- StreamCursor.new(spec) do
      ledger_binding =
        Map.merge(reply["binding"], %{
          stream_id: name,
          source_epoch: spec.source_epoch,
          descriptor_ref: spec.descriptor_ref,
          fence: receipt.fence,
          journal_id: receipt.journal_id
        })

      stream = %{
        spool: spool,
        socket: socket,
        name: name,
        spec: spec,
        binding: reply["binding"],
        ledger_binding: ledger_binding,
        ledger: nil,
        durable: receipt,
        cursor: %{
          cursor
          | next_sequence: receipt.durable_sequence,
            next_sample: receipt.durable_sample
        },
        hub: config["hub"],
        control_binding: admission["binding"],
        checkpoint: nil,
        gap: nil,
        transport_deadline: nil,
        deadline: config["session_deadline"],
        batch: [],
        token: nil,
        mark: nil
      }

      try do
        with :ok <- authority(stream) do
          if reply["type"] == "stream_closed" do
            terminal(stream, reply)
          else
            with {:ok, ledger} <-
                   Credit.new(ledger_binding, reply["credit_frames"], reply["credit_bytes"]),
                 {:ok, token, mark} <- Spool.subscribe(spool, name, reply["binding"]) do
              Process.monitor(spool)

              ledger = %{
                ledger
                | cursor: {receipt.durable_sequence, receipt.durable_sample},
                  receipt: receipt
              }

              drain(%{stream | ledger: ledger, token: token, mark: mark})
            end
          end
        end
      after
        Spool.invalidate(spool, reply["binding"])
      end
    else
      {:error, reason} -> {:error, {:stream_open, reason}}
    end
  end

  defp drain(stream) do
    with :ok <- authority(stream), {:ok, stream} <- replies(stream, 32) do
      drain_ready(stream)
    end
  end

  defp drain_ready(stream) do
    stats = Credit.stats(stream.ledger)
    sent = {stream.cursor.next_sequence, stream.cursor.next_sample}
    produced = {stream.mark["sequence"], stream.mark["sample"]}

    cond do
      System.monotonic_time(:millisecond) >= stream.deadline ->
        {:error, :upload_deadline}

      stream.checkpoint != nil or stream.gap != nil ->
        wait_event(stream)

      upload_complete?(stream.mark, sent, produced, stats) ->
        finish_upload(stream)

      sent != produced ->
        send_next(stream)

      stream.mark["done"] and stats.outstanding_frames > 0 ->
        checkpoint_and_wait(stream)

      true ->
        wait_event(stream)
    end
  end

  defp upload_complete?(mark, sent, produced, stats),
    do: mark["done"] and sent == produced and stats.outstanding_frames == 0

  defp checkpoint_and_wait(stream) do
    with {:ok, next} <- request_checkpoint(stream), do: wait_event(next)
  end

  defp send_next(stream) do
    with {:ok, stream} <- load_batch(stream),
         [{key, raw} | rest] <- stream.batch,
         true <- key == {stream.cursor.next_sequence, stream.cursor.next_sample},
         {:ok, metadata} <- Plan.record(raw, stream.spec),
         {:ok, cursor} <- Plan.advance(stream.cursor, metadata),
         {:ok, frame, bytes} <- outbound_record(metadata, raw, stream.binding) do
      send_with_credit(stream, key, rest, metadata, cursor, frame, bytes)
    else
      :absent -> {:error, :missing_source_batch}
      false -> {:error, :source_cursor_conflict}
      error -> error
    end
  end

  defp send_with_credit(stream, key, rest, metadata, cursor, frame, bytes) do
    stats = Credit.stats(stream.ledger)

    cond do
      metadata.kind == :gap and stats.outstanding_frames > 0 ->
        checkpoint_and_wait(stream)

      stats.available_frames == 0 or bytes > stats.available_bytes ->
        if stats.outstanding_frames == 0,
          do: {:error, :credit_limit},
          else: checkpoint_and_wait(stream)

      true ->
        send_record(stream, key, rest, metadata, cursor, frame, bytes)
    end
  end

  defp send_record(stream, key, rest, metadata, cursor, frame, bytes) do
    operation = %{
      id: metadata.id,
      fingerprint: metadata.fingerprint,
      bytes: bytes,
      kind: metadata.kind,
      first_sequence: elem(key, 0),
      first_sample: elem(key, 1),
      sequence: cursor.next_sequence,
      sample: cursor.next_sample
    }

    with {:ok, ledger, _} <- Credit.reserve(stream.ledger, stream.ledger_binding, operation),
         :ok <- authority(stream),
         :ok <- Transport.send_frame(stream.socket, frame) do
      next = %{
        stream
        | ledger: ledger,
          cursor: cursor,
          batch: rest,
          gap: if(metadata.kind == :gap, do: operation, else: nil),
          transport_deadline:
            stream.transport_deadline || System.monotonic_time(:millisecond) + 35_000
      }

      after_send(next, metadata.kind)
    end
  end

  defp after_send(stream, :frame) do
    left = Credit.stats(stream.ledger)

    if left.available_frames == 0 or left.available_bytes == 0,
      do: checkpoint_and_wait(stream),
      else: drain(stream)
  end

  defp after_send(stream, _), do: drain(stream)

  defp load_batch(%{batch: [_ | _]} = stream), do: {:ok, stream}

  defp load_batch(stream) do
    with {:ok, batch} <-
           Spool.read_batch(
             stream.spool,
             stream.name,
             {stream.cursor.next_sequence, stream.cursor.next_sample}
           ),
         do: {:ok, %{stream | batch: batch}}
  end

  defp outbound_record(%{kind: :frame}, raw, _), do: {:ok, {:binary, raw}, byte_size(raw)}

  defp outbound_record(%{gap: gap, id: id}, _, binding) do
    with {:ok, bytes} <-
           Wire.encode("gap", Map.merge(gap, %{"binding" => binding, "operation_id" => id})),
         do: {:ok, {:text, bytes}, byte_size(bytes)}
  end

  defp wait_event(stream) do
    deadline =
      min(stream.deadline, authority_deadline(stream) || System.monotonic_time(:millisecond))

    deadline =
      if stream.transport_deadline, do: min(deadline, stream.transport_deadline), else: deadline

    timeout = max(0, deadline - System.monotonic_time(:millisecond))

    case Transport.recv_event(stream.socket, stream.spool, stream.token, timeout) do
      :source_ready ->
        with {:ok, mark} <- Spool.snapshot(stream.spool, stream.token),
             do: drain(%{stream | mark: mark})

      :stale_wake ->
        wait_event(stream)

      reply ->
        with {:ok, next} <- handle_reply(stream, reply), do: drain(next)
    end
  end

  defp request_checkpoint(%{checkpoint: id} = stream) when not is_nil(id), do: {:ok, stream}

  defp request_checkpoint(stream) do
    id = Transport.operation_id()

    with :ok <- authority(stream),
         :ok <-
           Transport.send_json(stream.socket, "checkpoint", %{
             "binding" => stream.binding,
             "operation_id" => id
           }),
         do:
           {:ok,
            %{
              stream
              | checkpoint: id,
                transport_deadline:
                  stream.transport_deadline || System.monotonic_time(:millisecond) + 35_000
            }}
  end

  defp replies(stream, 0), do: {:ok, stream}

  defp replies(stream, budget) do
    case Transport.recv_nowait(stream.socket) do
      {:error, :timeout} -> {:ok, stream}
      reply -> with {:ok, next} <- handle_reply(stream, reply), do: replies(next, budget - 1)
    end
  end

  defp handle_reply(stream, {:ok, reply}) do
    cond do
      reply["binding"] != stream.binding ->
        {:ok, stream}

      authority(stream) != :ok ->
        {:error, :authority_expired}

      reply["type"] == "durable" ->
        durable_response(stream, reply)

      reply["type"] == "refused" ->
        handle_refusal(stream, reply)

      true ->
        {:error, :unexpected_reply}
    end
  end

  defp handle_reply(_, error), do: error

  defp handle_refusal(stream, reply) do
    with {:ok, operation} <-
           Credit.lookup(stream.ledger, stream.ledger_binding, reply["operation_id"]),
         true <-
           reply[if(operation.kind == :gap, do: "fingerprint", else: "transport_sha256")] ==
             operation.fingerprint do
      {:error, if(reply["retry"] == true, do: :binding_retired, else: :permanent_source_refusal)}
    else
      _ -> {:error, :conflicting_refusal}
    end
  end

  defp durable_response(stream, reply) do
    operation = reply["operation_id"]

    with true <- correlates_receipt?(stream, reply),
         {:ok, receipt} <- Receipt.parse(reply["receipt"]),
         :ok <- Receipt.observe(stream.durable, receipt),
         true <-
           receipt.durable_sequence <= stream.cursor.next_sequence and
             receipt.durable_sample <= stream.cursor.next_sample,
         :ok <- Spool.ack(stream.spool, stream.name, stream.binding, receipt),
         {:ok, ledger, _} <- Credit.acknowledge(stream.ledger, stream.ledger_binding, receipt) do
      {:ok, apply_durable_receipt(stream, receipt, ledger, operation)}
    else
      {:error, reason} -> {:error, {:uncovered_receipt, reason}}
      _ -> {:error, :uncovered_receipt}
    end
  end

  defp correlates_receipt?(stream, reply) do
    operation = reply["operation_id"]

    operation == nil or operation == stream.checkpoint or
      (stream.gap != nil and operation == stream.gap.id and
         reply["fingerprint"] == stream.gap.fingerprint)
  end

  defp apply_durable_receipt(stream, receipt, ledger, operation) do
    checkpoint =
      if operation != nil and operation == stream.checkpoint, do: nil, else: stream.checkpoint

    gap = if stream.gap != nil and operation == stream.gap.id, do: nil, else: stream.gap
    pending = Credit.stats(ledger).outstanding_frames > 0 or checkpoint != nil or gap != nil

    progressed =
      receipt.durable_sequence > stream.durable.durable_sequence or
        receipt.durable_sample > stream.durable.durable_sample

    deadline = durable_deadline(stream, pending, checkpoint, gap, progressed)

    %{
      stream
      | ledger: ledger,
        durable: receipt,
        checkpoint: checkpoint,
        gap: gap,
        transport_deadline: deadline
    }
  end

  defp durable_deadline(stream, pending, checkpoint, gap, progressed) do
    cond do
      not pending -> nil
      checkpoint != nil or gap != nil -> stream.transport_deadline
      progressed -> System.monotonic_time(:millisecond) + 35_000
      true -> stream.transport_deadline
    end
  end

  defp finish_upload(stream) do
    mark = stream.mark

    with true <-
           {stream.durable.durable_sequence, stream.durable.durable_sample} ==
             {mark["sequence"], mark["sample"]},
         :ok <- authority(stream),
         {:ok, reply} <-
           Transport.request(
             stream.socket,
             "finish_stream",
             %{
               "binding" => stream.binding,
               "sequence" => to_string(mark["sequence"]),
               "sample" => to_string(mark["sample"]),
               "interruption" => mark["interruption"]
             },
             35_000
           ),
         true <- reply["binding"] == stream.binding,
         :ok <- authority(stream),
         :ok <- Spool.ack(stream.spool, stream.name, stream.binding, reply["receipt"]) do
      terminal(stream, reply)
    else
      false -> {:error, :incomplete_source_drain}
      error -> error
    end
  end

  defp terminal(stream, reply) do
    mark = Spool.watermark(stream.spool, stream.name)

    with true <-
           reply["type"] == "stream_closed" and reply["terminal"] in ~w(finished interrupted),
         {:ok, receipt} <- Receipt.parse(reply["receipt"]),
         true <-
           mark["done"] and
             {receipt.durable_sequence, receipt.durable_sample} ==
               {mark["sequence"], mark["sample"]} do
      :ok
    else
      {:error, reason} -> {:interrupted, {:premature_terminal, reason}}
      _ -> {:interrupted, :premature_terminal}
    end
  end

  defp authority(stream) do
    case authority_deadline(stream) do
      deadline when is_integer(deadline) ->
        if System.monotonic_time(:millisecond) < deadline,
          do: :ok,
          else: {:error, :authority_expired}

      _ ->
        {:error, :authority_expired}
    end
  end

  defp authority_deadline(stream) do
    case :ets.lookup(stream.hub, :authority) do
      [{:authority, binding, deadline}] when binding == stream.control_binding -> deadline
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp production_deadline(hub) do
    case :ets.lookup(hub, :production_deadline) do
      [{:production_deadline, deadline}] -> deadline
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp production_authorized?(hub) do
    case production_deadline(hub) do
      deadline when is_integer(deadline) -> System.monotonic_time(:millisecond) < deadline
      _ -> false
    end
  end
end
