defmodule MedFabric.Handheld.Spool do
  @moduledoc "One OS-locked spool: synchronized source records and canonical durable receipts precede reclamation."
  use GenServer, restart: :temporary, shutdown: 35_000
  import Bitwise, only: [band: 2]
  alias MedEx.{Receipt, Serialization, StreamCursor, StreamSpec}
  alias MedEx.Storage.EffectiveUID
  alias MedFabric.Handheld.Diagnostics
  alias MedFabric.Handheld.Spool.{Batch, Metadata, Plan}
  @namespace %{"schema" => "mf_handheld.spool", "revision" => 3}
  @max_records Metadata.max_records()
  @root_metadata ~w(identity.json source_started.json result.json inventory.json monitor.json provisional.bin)

  def start_link(opts) do
    case GenServer.start_link(__MODULE__, {self(), opts}) do
      {:error, {:shutdown, reason}} -> {:error, reason}
      result -> result
    end
  end

  def ownership(pid, queue), do: call(pid, {:ownership, queue})
  def subscribe(pid, stream, binding), do: call(pid, {:subscribe, stream, binding})
  def snapshot(pid, token), do: call(pid, {:snapshot, token})
  def read_batch(pid, stream, key), do: call(pid, {:read_batch, stream, key}, 30_000)

  def register(pid, spec), do: call(pid, {:register, spec}, 30_000)

  def put(pid, "events", sequence, bytes),
    do: call(pid, {:event, sequence, bytes}, 30_000)

  def put_batch_and_advance(pid, root, stream, items, timeout \\ 30_000),
    do: spool_call(pid, {:batch, root, stream, items}, stream, timeout)

  def watermark(pid, stream), do: call(pid, {:watermark, stream})

  def persist_watermark(pid, stream),
    do: call(pid, {:persist_watermark, stream}, 30_000)

  def finish_source(pid, stream, sequence, sample, interruption),
    do: call(pid, {:finish_source, stream, sequence, sample, interruption}, 30_000)

  def get(pid, stream, position), do: call(pid, {:get, stream, position})

  def activate(pid, stream, spec, reply),
    do: call(pid, {:activate, stream, spec, reply}, 30_000)

  def ack(pid, stream, binding, receipt),
    do: spool_call(pid, {:ack, stream, binding, receipt}, stream, 30_000)

  def invalidate(pid, binding), do: call(pid, {:invalidate, binding})
  def event_activate(pid, binding), do: call(pid, {:event_activate, binding})

  def event_ack(pid, binding, sequence, id, digest),
    do: call(pid, {:event_ack, binding, sequence, id, digest}, 30_000)

  def event_seal(pid, binding, inventory),
    do: call(pid, {:event_seal, binding, inventory}, 30_000)

  def stats(pid), do: call(pid, :stats)

  def write_metadata(pid, name, bytes),
    do: call(pid, {:write_metadata, name, bytes}, 30_000)

  def append_trace(pid, bytes), do: call(pid, {:append_trace, bytes}, 2_000)

  def format_status(status), do: Diagnostics.format_status(status)

  def init({caller, opts}) do
    Process.flag(:trap_exit, true)

    case initialize(opts) do
      {:stop, reason} ->
        Process.unlink(caller)
        {:stop, {:shutdown, reason}}

      success ->
        success
    end
  end

  defp initialize(opts) when is_list(opts) do
    case opts[:root_owner] do
      owner when is_pid(owner) ->
        with true <- is_binary(opts[:root]) and opts[:queue] in ["audio", "ecg", "events"],
             {:ok, ownership} <- ownership(owner, opts[:queue]) do
          Process.monitor(owner)
          initialize_child(ownership, owner, opts)
        else
          _ -> {:stop, :invalid_spool_owner}
        end

      nil ->
        initialize_root(opts)

      _ ->
        {:stop, :invalid_spool_owner}
    end
  end

  defp initialize_child(ownership, owner, opts) do
    ownership =
      Map.merge(ownership, %{
        root_owner: owner,
        owns_lock: false,
        queue: opts[:queue],
        record_limit: opts[:record_limit] || @max_records
      })

    result =
      if Path.expand(opts[:root]) == ownership.root,
        do: initialize(ownership, opts[:limit] || 67_108_864),
        else: {:error, :invalid_spool_owner}

    case result do
      {:ok, state} ->
        {:ok, state}

      {:error, reason} ->
        queue_quiescent(ownership)
        {:stop, reason}
    end
  end

  defp initialize_root(opts) do
    with root when is_binary(root) <- opts[:root],
         limit when is_integer(limit) and limit > 0 and limit <= 536_870_912 <-
           opts[:limit] || 67_108_864,
         {:ok, uid} <- EffectiveUID.resolve(),
         :ok <- check_existing_namespace(root),
         :ok <- prepare_root(root, uid),
         {:ok, %{major_device: device, inode: inode}} <- File.lstat(root),
         {:ok, owner} <- lock(root) do
      {guardian, guardian_ref, guardian_token} = transfer_lock(owner)

      ownership = %{
        root: Path.expand(root),
        root_identity: {device, inode},
        owner: owner,
        guardian: guardian,
        guardian_ref: guardian_ref,
        guardian_token: guardian_token,
        uid: uid,
        root_owner: self(),
        owns_lock: true,
        queue: opts[:queue] || "audio",
        record_limit: opts[:record_limit] || @max_records
      }

      initialize_owned_root(ownership, limit)
    else
      {:error, reason} -> {:stop, reason}
      _ -> {:stop, :invalid_spool_options}
    end
  end

  defp initialize_owned_root(ownership, limit) do
    result =
      if ownership.queue in ["root", "audio", "ecg", "events"] and owned_root?(ownership),
        do: initialize(ownership, limit),
        else: {:error, :unsafe_spool_root}

    case result do
      {:ok, state} ->
        {:ok, state}

      {:error, reason} ->
        release_lock(ownership)
        {:stop, reason}
    end
  end

  defp call(pid, request, timeout \\ 5_000) do
    GenServer.call(pid, request, timeout)
  catch
    :exit, failure ->
      reason =
        case failure do
          {reason, {GenServer, :call, _}} -> reason
          reason -> reason
        end

      Diagnostics.warning("spool_call", reason, __STACKTRACE__)
      exit(Diagnostics.shutdown_reason(reason))
  end

  defp spool_call(pid, request, stream, timeout) do
    observer = Application.get_env(:mf_handheld, :spool_timing_observer)

    if observer && timing_sample?(elem(request, 0)) do
      started = System.monotonic_time(:microsecond)

      case call(pid, {:timed, request}, timeout) do
        {:timed, reply, entered, finished} ->
          observer.(stream, elem(request, 0), entered - started, finished - entered)
          reply

        reply ->
          reply
      end
    else
      call(pid, request, timeout)
    end
  end

  # Only lab callers install an observer. Sample their first call of each kind and every 64th thereafter.
  defp timing_sample?(operation) do
    key = {__MODULE__, :timing_count, operation}
    index = Process.get(key, 0)
    Process.put(key, rem(index + 1, 64))
    index == 0
  end

  def handle_call({:timed, request}, from, state) do
    entered = System.monotonic_time(:microsecond)

    case dispatch_call(request, from, state) do
      {:reply, reply, next} ->
        {:reply, {:timed, reply, entered, System.monotonic_time(:microsecond)}, next}

      stop ->
        stop
    end
  end

  def handle_call(request, from, state), do: dispatch_call(request, from, state)

  defp dispatch_call(request, from, state) do
    Diagnostics.protect("spool", state, fn ->
      if owned_root?(state),
        do: handle_owned_call(request, from, state),
        else: {:stop, :normal, {:error, :unsafe_spool_root}, state}
    end)
  end

  defp owned_root?(state) do
    with true <- Process.alive?(state.root_owner),
         true <- Port.info(state.owner) != nil,
         {:ok, uid} <- EffectiveUID.resolve(),
         true <- uid == state.uid,
         {:ok, %{type: :directory, uid: ^uid, mode: mode, major_device: device, inode: inode}} <-
           File.lstat(state.root),
         true <- band(mode, 0o022) == 0 and {device, inode} == state.root_identity,
         :ok <- trusted_ancestors(state.root, uid) do
      true
    else
      _ -> false
    end
  end

  defp handle_owned_call({:ownership, queue}, {pid, _}, %{owns_lock: true, queue: "root"} = state)
       when queue in ["audio", "ecg", "events"] do
    case state.queue_owners[queue] do
      nil ->
        ref = Process.monitor(pid)
        token = make_ref()
        next = %{state | queue_owners: Map.put(state.queue_owners, queue, {pid, ref, token})}
        {:reply, {:ok, queue_ownership(state, token)}, next}

      {^pid, _, token} ->
        {:reply, {:ok, queue_ownership(state, token)}, state}

      _ ->
        {:reply, {:error, :queue_already_owned}, state}
    end
  end

  defp handle_owned_call({:register, %StreamSpec{stream_id: name} = spec}, _, state)
       when name in ["audio", "ecg"] and name == state.queue do
    case register_stream(state, spec) do
      {:ok, stream} -> {:reply, :ok, %{state | streams: Map.put(state.streams, name, stream)}}
      error -> {:reply, error, state}
    end
  end

  defp handle_owned_call({:register, _}, _, state), do: {:reply, {:error, :invalid_stream}, state}

  defp handle_owned_call({:batch, root, name, items}, _, state)
       when is_list(items) and length(items) in 1..64 do
    with true <- Path.expand(root) == state.root,
         {:ok, stream} <- Map.fetch(state.streams, name),
         true <- not stream.done do
      case install_batch(state, name, stream, items) do
        {:ok, next} -> {:reply, :ok, wake(next)}
        {:error, _} = error -> {:reply, error, state}
      end
    else
      _ -> {:reply, {:error, :invalid_source_batch}, state}
    end
  rescue
    error in [File.Error, MatchError, ArgumentError] ->
      Diagnostics.warning("spool_batch_#{name}", error, __STACKTRACE__)

      {:stop, Diagnostics.shutdown_reason(:local_outcome_unknown), {:error, :outcome_unknown},
       state}
  end

  defp handle_owned_call({:batch, _, _, _}, _, state),
    do: {:reply, {:error, :invalid_source_batch}, state}

  defp handle_owned_call({:watermark, name}, _, state),
    do: {:reply, mark(state.streams[name]), state}

  defp handle_owned_call({:persist_watermark, name}, _, state) do
    case state.streams[name] do
      nil ->
        {:reply, {:error, :unknown_stream}, state}

      stream ->
        write!(Path.join([state.root, name, "source.json"]), JSON.encode!(produced_mark(stream)))
        {:reply, :ok, state}
    end
  end

  defp handle_owned_call({:finish_source, name, q, sample, interruption}, _, state) do
    with %{cursor: _} = stream <- state.streams[name],
         true <- source_counter?(q) and source_counter?(sample),
         true <- is_nil(interruption) or is_binary(interruption) do
      finish_source_at(state, name, stream, {q, sample}, interruption)
    else
      _ -> {:reply, {:error, :source_cursor_conflict}, state}
    end
  end

  defp handle_owned_call({:subscribe, name, binding}, {pid, _}, state) do
    if name == state.queue and state.active[name] == binding do
      state = clear_subscription(state)
      token = make_ref()

      registration = %{
        pid: pid,
        binding: binding,
        token: token,
        ref: Process.monitor(pid),
        pending: false
      }

      {:reply, {:ok, token, mark(state.streams[name])}, %{state | subscription: registration}}
    else
      {:reply, {:error, :stale_binding}, state}
    end
  end

  defp handle_owned_call(
         {:snapshot, token},
         {pid, _},
         %{subscription: %{token: token, pid: pid} = registration} = state
       ),
       do:
         {:reply, {:ok, mark(state.streams[state.queue])},
          %{state | subscription: %{registration | pending: false}}}

  defp handle_owned_call({:snapshot, _}, _, state),
    do: {:reply, {:error, :stale_subscription}, state}

  defp handle_owned_call({:get, "events", key}, _, state) do
    case state.files[{"events", key}] do
      nil -> {:reply, :absent, state}
      file -> {:reply, {:ok, read_record!(file.path)}, state}
    end
  end

  defp handle_owned_call({:get, name, key}, _, state) do
    reply =
      with {:ok, records} <- read_source_batch(state, name, key),
           {^key, raw} <- Enum.find(records, fn {position, _} -> position == key end),
           do: {:ok, raw}

    {:reply, reply, state}
  end

  defp handle_owned_call({:read_batch, name, key}, _, state),
    do: {:reply, read_source_batch(state, name, key), state}

  defp handle_owned_call({:activate, name, spec, reply}, _, state) when is_map(reply) do
    with {:ok, stream} <- Map.fetch(state.streams, name),
         true <- stream.spec == spec,
         true <- reply["type"] in ["durable", "stream_closed"],
         false <- Map.has_key?(reply, "event_id") or Map.has_key?(reply, "fingerprint"),
         {:ok, receipt} <- Receipt.parse(reply["receipt"]),
         :ok <- binding_valid(reply["binding"], spec, receipt),
         :ok <- activation_progress(stream.ack, reply["binding"], receipt, reply["handoff"]),
         {:ok, keys} <- covered(stream, receipt) do
      next = persist_ack(state, name, stream, reply["binding"], receipt, keys)
      {:reply, {:ok, receipt}, %{next | active: Map.put(next.active, name, reply["binding"])}}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :invalid_activation}, state}
    end
  end

  defp handle_owned_call({:activate, _, _, _}, _, state),
    do: {:reply, {:error, :invalid_activation}, state}

  defp handle_owned_call({:ack, name, binding, wire}, _, state) do
    with ^binding <- state.active[name],
         true <- is_map(binding),
         {:ok, stream} <- Map.fetch(state.streams, name),
         {:ok, receipt} <- Receipt.parse(wire),
         :ok <- binding_valid(binding, stream.spec, receipt),
         :ok <- Receipt.observe(stream.ack.receipt, receipt),
         {:ok, keys} <- covered(stream, receipt) do
      {:reply, :ok, persist_ack(state, name, stream, binding, receipt, keys)}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale_binding}, state}
    end
  end

  defp handle_owned_call({:invalidate, binding}, _, state) do
    base? =
      is_map(binding) and
        Enum.sort(Map.keys(binding)) == Enum.sort(~w(acquisition profile generation connection))

    active =
      Map.reject(state.active, fn {_, value} ->
        value == binding or
          (base? and
             Map.take(value, ~w(acquisition profile generation)) ==
               Map.take(binding, ~w(acquisition profile generation)))
      end)

    state = if state.active != active, do: clear_subscription(state), else: state

    {:reply, :ok,
     %{
       state
       | active: active,
         events_binding: if(state.events_binding == binding, do: nil, else: state.events_binding)
     }}
  end

  defp handle_owned_call({:event, sequence, bytes}, _, state)
       when state.queue == "events" and is_integer(sequence) and sequence >= 0 and
              is_binary(bytes) and
              byte_size(bytes) <= 16_384 do
    key = {"events", sequence}

    cond do
      not valid_event?(bytes, sequence, state.root) ->
        {:reply, {:error, :invalid_source_event}, state}

      state.files[key] != nil ->
        {:reply, duplicate_event(state.files[key], bytes), state}

      event_capacity_exceeded?(state, bytes) ->
        {:reply, {:error, :spool_full}, state}

      true ->
        path = record_path(state.root, "events", sequence)
        link_record!(path, :crypto.hash(:sha256, bytes) <> bytes)
        size = byte_size(bytes) + 32

        {:reply, :ok,
         %{
           state
           | files: Map.put(state.files, key, %{path: path, size: size, count: 1}),
             bytes: state.bytes + size,
             maximum: max(state.maximum, state.bytes + size)
         }}
    end
  end

  defp handle_owned_call({:event_activate, binding}, _, state) do
    history = Path.join([state.root, "events", "binding.json"])
    identity = read_json(Path.join(state.root, "identity.json"), nil)

    with true <- is_map(binding) and is_map(identity),
         true <-
           Enum.sort(Map.keys(binding)) ==
             Enum.sort(~w(acquisition profile generation connection)),
         true <-
           binding["profile"] == "plx_spot_check" and identity["profile"] == "plx_spot_check" and
             binding["acquisition"] == identity["acquisition"],
         true <- MedEx.ContractRules.id?(binding["connection"]),
         {:ok, generation} <- Serialization.parse_uint64(binding["generation"]),
         true <- generation in 1..0x7FFFFFFFFFFFFFFF,
         previous <- read_json(history, nil),
         :ok <- event_generation(previous, binding, generation) do
      if previous != binding, do: write!(history, JSON.encode!(binding))
      {:reply, :ok, %{state | events_binding: binding}}
    else
      _ -> {:reply, {:error, :invalid_binding}, state}
    end
  end

  defp handle_owned_call({:event_ack, binding, sequence, id, digest}, _, state) do
    with true <- binding == state.events_binding and is_map(binding),
         {:ok, file} <- Map.fetch(state.files, {"events", sequence}),
         raw <- read_record!(file.path),
         true <- valid_event?(raw, sequence, state.root),
         {:ok, event} when is_map(event) <- JSON.decode(raw),
         true <- event["event_id"] == id and Serialization.digest(event) == digest do
      if read_json(file.path <> ".receipt", nil) != [id, digest],
        do: write!(file.path <> ".receipt", MedEx.CanonicalJSON.encode([id, digest]))

      {:reply, :ok, state}
    else
      _ -> {:reply, {:error, :event_conflict}, state}
    end
  end

  defp handle_owned_call({:event_seal, binding, inventory}, _, state) do
    files = Enum.filter(state.files, fn {{name, _}, _} -> name == "events" end)
    seal_path = Path.join([state.root, "events", "seal.json"])
    saved = read_json(seal_path, nil)

    valid = valid_seal?(state, binding, inventory, saved, files)

    if valid do
      # The complete authenticated remote inventory is persisted before any local deletion.
      if saved == nil, do: write!(seal_path, JSON.encode!(inventory))

      next =
        Enum.reduce(files, state, fn {key, file}, acc ->
          File.rm!(file.path)
          File.rm(file.path <> ".receipt")
          %{acc | files: Map.delete(acc.files, key), bytes: acc.bytes - file.size}
        end)

      sync_dir!(Path.join(state.root, "events"))
      {:reply, :ok, next}
    else
      {:reply, {:error, :event_inventory_conflict}, state}
    end
  end

  defp handle_owned_call(:stats, _, state),
    do: {:reply, Map.take(state, [:bytes, :maximum, :limit, :reclamation_visits]), state}

  defp handle_owned_call({:write_metadata, name, bytes}, _, %{owns_lock: true} = state)
       when name in @root_metadata and is_binary(bytes) do
    path = Path.join(state.root, name)

    if byte_size(bytes) <= Metadata.limit(path) do
      write!(path, bytes)
      {:reply, :ok, state}
    else
      {:reply, {:error, :metadata_limit}, state}
    end
  end

  defp handle_owned_call({:append_trace, bytes}, _, %{owns_lock: true} = state)
       when is_binary(bytes) and byte_size(bytes) <= 512 do
    result = File.write(Path.join(state.root, "monitor-truth.jsonl"), bytes, [:append])
    {:reply, result, state}
  end

  defp handle_owned_call(_, _, state), do: {:reply, {:error, :invalid_spool_operation}, state}

  defp queue_ownership(state, token),
    do: state |> Map.take([:root, :root_identity, :owner, :uid]) |> Map.put(:queue_token, token)

  defp initialize(%{root: root} = ownership, limit) do
    namespace = Path.join(root, "namespace.json")

    with true <-
           is_integer(limit) and limit in 1..536_870_912 and
             ownership.record_limit in 1..@max_records,
         :ok <- namespace(root, namespace),
         :ok <-
           if(ownership.owns_lock,
             do:
               clean_staging(
                 root,
                 ~r/\A(?:(?:identity|source_started|result|inventory|monitor)\.json|provisional\.bin)\.tmp\.[A-Za-z0-9_-]{16}\z/
               ),
             else: :ok
           ),
         {:ok, records, bytes} <- load_records(root, ownership.queue),
         true <-
           Enum.reduce(records, 0, fn {_, file}, sum -> sum + file.count end) <=
             ownership.record_limit and bytes <= limit do
      {:ok,
       Map.merge(ownership, %{
         limit: limit,
         bytes: bytes,
         maximum: bytes,
         files: records,
         streams: %{},
         active: %{},
         events_binding: nil,
         reclamation_visits: 0,
         subscription: nil,
         queue_owners: %{},
         needs_sweep: MapSet.new(["audio", "ecg"])
       })}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_spool_inventory}
    end
  rescue
    error in [File.Error, JSON.DecodeError, ArgumentError, MatchError] ->
      Diagnostics.warning("spool_inventory", error, __STACKTRACE__)
      {:error, :corrupt_spool}
  end

  defp prepare_root(root, uid) do
    with true <- Path.type(root) == :absolute,
         :ok <- trusted_ancestors(root, uid),
         :ok <- File.mkdir_p(root),
         {:ok, stat} <- File.lstat(root),
         true <- stat.type == :directory and stat.uid == uid,
         :ok <- File.chmod(root, 0o700) do
      :ok
    else
      _ -> {:error, :unsafe_spool_root}
    end
  end

  defp trusted_ancestors(root, uid) do
    paths = Path.expand(root) |> Path.split() |> Enum.scan(&Path.join(&2, &1))

    Enum.reduce_while(paths, :ok, fn path, :ok ->
      trusted_ancestor(path, uid)
    end)
  rescue
    _ in [ArgumentError, ErlangError, MatchError] -> {:error, :unsafe_spool_root}
  end

  defp check_existing_namespace(root) do
    case File.lstat(root) do
      {:ok, %{type: :directory}} -> check_nonempty_namespace(root)
      _ -> :ok
    end
  rescue
    _ in [File.Error, JSON.DecodeError, ArgumentError] -> {:error, :corrupt_spool}
  end

  defp check_nonempty_namespace(root) do
    if File.ls!(root) -- ["spool.lock"] == [] do
      :ok
    else
      case read_json(Path.join(root, "namespace.json"), nil) do
        value when value == @namespace -> :ok
        nil -> {:error, :incompatible_spool}
        _ -> {:error, :corrupt_spool}
      end
    end
  end

  defp namespace(root, path) do
    case read_json(path, nil) do
      value when value == @namespace ->
        :ok

      nil ->
        if File.ls!(root) -- ["spool.lock"] == [] do
          write!(path, JSON.encode!(@namespace))
          :ok
        else
          {:error, :incompatible_spool}
        end

      _ ->
        {:error, :corrupt_spool}
    end
  end

  defp load_records(root, queue) do
    Enum.reduce_while(if(queue == "root", do: [], else: [queue]), {:ok, %{}, 0}, fn name,
                                                                                    {:ok, all,
                                                                                     total} ->
      load_stream_records(root, name, all, total)
    end)
  catch
    :spool_metadata_limit -> {:error, :spool_metadata_limit}
  end

  defp clean_staging(dir, pattern) do
    names = File.ls!(dir)
    if length(names) > @max_records + 64, do: raise(ArgumentError, "spool metadata limit")
    stale = Enum.filter(names, &Regex.match?(pattern, &1))
    Enum.each(stale, &File.rm!(Path.join(dir, &1)))
    if stale != [], do: sync_dir!(dir)
    :ok
  end

  defp file_key("events", file) do
    [_, number] = Regex.run(~r/\A(0|[1-9][0-9]*)\.rec\z/, file)
    {:ok, value} = Serialization.parse_uint64(number)
    value
  end

  defp file_key(_, file) do
    [_, q, sample] = Regex.run(~r/\A(0|[1-9][0-9]*)-(0|[1-9][0-9]*)\.batch\z/, file)
    {:ok, q} = Serialization.parse_uint64(q)
    {:ok, sample} = Serialization.parse_uint64(sample)
    {q, sample}
  end

  defp register_stream(state, spec) do
    name = spec.stream_id
    descriptor_file = Path.join([state.root, name, "descriptor.json"])
    wire = Serialization.to_map(spec)

    with :ok <- StreamSpec.validate(spec),
         true <- spec.descriptor_ref == Serialization.descriptor_ref(spec),
         old <- read_json(descriptor_file, nil),
         true <- old == nil or old == wire,
         {:ok, initial} <- StreamCursor.new(spec),
         {:ok, saved_ack} <- load_ack(state.root, name, spec),
         {:ok, records} <- load_metadata(state, spec),
         base =
           if(saved_ack,
             do: %{
               initial
               | next_sequence: saved_ack.receipt.durable_sequence,
                 next_sample: saved_ack.receipt.durable_sample
             },
             else: initial
           ),
         {:ok, cursor} <- Plan.tail(records, base),
         :ok <- complete_inventory(records, base, cursor),
         saved <- read_json(Path.join([state.root, name, "source.json"]), nil),
         :ok <- validate_watermark(saved, cursor) do
      if old == nil, do: write!(descriptor_file, JSON.encode!(wire))

      {:ok,
       %{
         spec: spec,
         records: records,
         cursor: cursor,
         produced:
           if(saved,
             do: {saved["sequence"], saved["sample"]},
             else: {cursor.next_sequence, cursor.next_sample}
           ),
         ack: saved_ack,
         done: saved != nil and saved["done"] == true,
         interruption: if(saved, do: saved["interruption"], else: nil)
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :source_identity_or_coverage}
    end
  rescue
    error in [File.Error, JSON.DecodeError, ArgumentError, MatchError] ->
      Diagnostics.warning("spool_source_state", error, __STACKTRACE__)
      {:error, :corrupt_source_state}
  end

  defp duplicate_event(file, bytes) do
    if read_record!(file.path) == bytes, do: :ok, else: {:error, :event_conflict}
  end

  defp source_counter?(value), do: is_integer(value) and value in 0..0xFFFFFFFFFFFFFFFF

  defp finish_source_at(state, name, stream, {q, sample} = position, interruption) do
    current = {stream.cursor.next_sequence, stream.cursor.next_sample}

    if q >= elem(current, 0) and sample >= elem(current, 1) and
         valid_source_interruption?(interruption, current, position) do
      produced = {max(q, elem(stream.produced, 0)), max(sample, elem(stream.produced, 1))}
      next = %{stream | done: true, interruption: interruption, produced: produced}
      write!(Path.join([state.root, name, "source.json"]), JSON.encode!(produced_mark(next)))
      {:reply, :ok, wake(%{state | streams: Map.put(state.streams, name, next)})}
    else
      {:reply, {:error, :invalid_interruption}, state}
    end
  end

  defp valid_source_interruption?(nil, current, position), do: current == position

  defp valid_source_interruption?(interruption, _, _) do
    is_binary(interruption) and byte_size(interruption) <= 96 and
      MedEx.ContractRules.id?(interruption)
  end

  defp load_metadata(state, spec) do
    Enum.reduce_while(state.files, {:ok, %{}}, fn
      {{name, key}, file}, {:ok, all} when name == spec.stream_id ->
        merge_batch_metadata(spec, key, file, all)

      _, {:ok, all} ->
        {:cont, {:ok, all}}
    end)
  end

  defp merge_batch_metadata(spec, key, file, all) do
    with {:ok, records, _} <- verify_batch(file.path, spec),
         true <- hd(records).key == key do
      entries =
        Map.new(records, fn metadata ->
          {metadata.key,
           metadata
           |> Plan.compact()
           |> Map.merge(%{path: file.path, batch_key: key, size: file.size})}
        end)

      if Enum.any?(Map.keys(entries), &Map.has_key?(all, &1)),
        do: {:halt, {:error, :overlapping_batches}},
        else: {:cont, {:ok, Map.merge(all, entries)}}
    else
      _ -> {:halt, {:error, :corrupt_source_batch}}
    end
  end

  defp complete_inventory(records, base, cursor) do
    with {:ok, visited} <-
           Plan.coverage(records, base, {cursor.next_sequence, cursor.next_sample}) do
      visited = MapSet.new(visited)

      valid =
        Enum.all?(records, fn {key, metadata} ->
          record_covered?(base, visited, key, metadata)
        end)

      if valid, do: :ok, else: {:error, :source_discontinuity}
    end
  end

  defp load_ack(root, name, spec) do
    case read_json(Path.join([root, name, "ack.json"]), nil) do
      nil ->
        {:ok, nil}

      %{"binding" => binding, "receipt" => wire} = ack when map_size(ack) == 2 ->
        with {:ok, receipt} <- Receipt.parse(wire),
             :ok <- binding_valid(binding, spec, receipt) do
          {:ok, %{binding: binding, receipt: receipt}}
        else
          _ -> {:error, :corrupt_receipt}
        end

      _ ->
        {:error, :corrupt_receipt}
    end
  end

  defp validate_watermark(nil, _), do: :ok

  defp validate_watermark(%{"sequence" => q, "sample" => sample, "done" => done}, cursor) do
    cond do
      not source_counter?(q) or not source_counter?(sample) or not is_boolean(done) ->
        {:error, :corrupt_source_watermark}

      done and (q < cursor.next_sequence or sample < cursor.next_sample) ->
        {:error, :terminal_source_conflict}

      true ->
        :ok
    end
  end

  defp validate_watermark(_, _), do: {:error, :corrupt_source_watermark}

  defp install_batch(state, name, stream, items) do
    with {:ok, raw, records, cursor} <- plan_batch(stream, items),
         {:ok, bytes} <- Batch.encode(raw),
         key = hd(records).key,
         true <- state.files[{name, key}] == nil,
         true <- state.bytes + byte_size(bytes) <= state.limit,
         true <- map_size(stream.records) + length(records) <= state.record_limit,
         :ok <- physical_headroom(state.root, byte_size(bytes)) do
      path = record_path(state.root, name, key)
      link_record!(path, bytes)

      metadata =
        Map.new(records, fn record ->
          {record.key,
           record
           |> Plan.compact()
           |> Map.merge(%{path: path, batch_key: key, size: byte_size(bytes)})}
        end)

      batch = %{
        path: path,
        size: byte_size(bytes),
        count: length(records),
        ending: {cursor.next_sequence, cursor.next_sample}
      }

      next_stream = %{
        stream
        | cursor: cursor,
          records: Map.merge(stream.records, metadata),
          produced:
            {max(cursor.next_sequence, elem(stream.produced, 0)),
             max(cursor.next_sample, elem(stream.produced, 1))}
      }

      {:ok,
       %{
         state
         | files: Map.put(state.files, {name, key}, batch),
           bytes: state.bytes + byte_size(bytes),
           maximum: max(state.maximum, state.bytes + byte_size(bytes)),
           streams: Map.put(state.streams, name, next_stream)
       }}
    else
      false -> {:error, :spool_full}
      error -> error
    end
  end

  defp plan_batch(stream, items) do
    Enum.reduce_while(items, {:ok, [], [], stream.cursor}, fn
      {q, raw, next_q, next_sample}, {:ok, raws, records, cursor} ->
        with {:ok, metadata} <- Plan.record(raw, stream.spec),
             true <- elem(metadata.key, 0) == q,
             {:ok, next} <- Plan.advance(cursor, metadata),
             true <- {next.next_sequence, next.next_sample} == {next_q, next_sample},
             true <- homogeneous?(records, metadata) do
          {:cont, {:ok, [raw | raws], [metadata | records], next}}
        else
          _ -> {:halt, {:error, :invalid_source_batch}}
        end

      _, _ ->
        {:halt, {:error, :invalid_source_batch}}
    end)
    |> case do
      {:ok, raws, records, cursor} -> {:ok, Enum.reverse(raws), Enum.reverse(records), cursor}
      error -> error
    end
  end

  defp homogeneous?([], _), do: true

  defp homogeneous?([%{kind: :frame, config_epoch: config} | _], %{
         kind: :frame,
         config_epoch: config
       }),
       do: true

  defp homogeneous?(_, _), do: false

  defp physical_headroom(root, install_bytes) do
    case System.cmd("stat", ["-f", "-c", "%a %S %d", root], stderr_to_stdout: true) do
      {output, 0} ->
        parse_headroom(output, install_bytes)

      _ ->
        {:error, :storage_headroom_unknown}
    end
  rescue
    _ -> {:error, :storage_headroom_unknown}
  end

  defp parse_headroom(output, install_bytes) do
    case String.split(String.trim(output)) |> Enum.map(&Integer.parse/1) do
      [{blocks, ""}, {block_bytes, ""}, {inodes, ""}] when blocks >= 0 and block_bytes > 0 ->
        if blocks * block_bytes >= 1_048_576 + install_bytes * 2 and inodes >= 16,
          do: :ok,
          else: {:error, :spool_full}

      _ ->
        {:error, :storage_headroom_unknown}
    end
  end

  defp mark(nil), do: %{"sequence" => 0, "sample" => 0, "done" => false}

  defp mark(stream),
    do: %{
      "sequence" => stream.cursor.next_sequence,
      "sample" => stream.cursor.next_sample,
      "done" => stream.done,
      "interruption" => stream.interruption
    }

  defp produced_mark(stream) do
    mark(stream)
    |> Map.put("sequence", elem(stream.produced, 0))
    |> Map.put("sample", elem(stream.produced, 1))
  end

  defp binding_valid(binding, spec, receipt) when is_map(binding) do
    with true <-
           Enum.sort(Map.keys(binding)) ==
             Enum.sort(~w(acquisition profile generation connection stream fence journal_id)),
         true <-
           binding["acquisition"] == spec.acquisition_id and binding["profile"] == "paired_exam" and
             binding["stream"] == spec.stream_id,
         {:ok, generation} <- Serialization.parse_uint64(binding["generation"]),
         true <- generation in 1..0x7FFFFFFFFFFFFFFF,
         true <- Enum.all?(~w(connection fence journal_id), &MedEx.ContractRules.id?(binding[&1])),
         :ok <-
           Receipt.validate_identity(receipt, %{
             stream_id: spec.stream_id,
             source_epoch: spec.source_epoch,
             descriptor_ref: spec.descriptor_ref,
             fence: binding["fence"],
             journal_id: binding["journal_id"]
           }) do
      :ok
    else
      _ -> {:error, :receipt_identity}
    end
  end

  defp binding_valid(_, _, _), do: {:error, :invalid_binding}
  defp activation_progress(nil, _, _, nil), do: :ok

  defp activation_progress(nil, _, receipt, handoff) do
    verify_handoff(nil, receipt, handoff)
  end

  defp activation_progress(old, binding, receipt, handoff) do
    with {:ok, previous_gen} <- Serialization.parse_uint64(old.binding["generation"]),
         {:ok, generation} <- Serialization.parse_uint64(binding["generation"]),
         true <- generation >= previous_gen do
      check_activation_progress(old, receipt, handoff, generation, previous_gen)
    else
      _ -> {:error, :stale_generation}
    end
  end

  defp verify_handoff(
         local,
         receipt,
         %{
           "previous" => previous,
           "successor" => successor,
           "imported" => imported,
           "asserted_by" => "authenticated_host"
         } = proof
       ) do
    ancestors = Map.get(proof, "ancestors", [])

    with true <- Map.keys(proof) -- ~w(asserted_by imported previous successor ancestors) == [],
         true <-
           is_list(ancestors) and
             length(ancestors) < MedEx.RecordingLimits.maximum().predecessor_depth,
         {:ok, host_previous} <- Receipt.parse(previous),
         :ok <-
           Receipt.handoff(host_previous, receipt, host_assertion(previous, successor, imported)) do
      verify_ancestors(local, host_previous, ancestors)
    else
      false -> {:error, :unverified_handoff}
      error -> error
    end
  end

  defp verify_handoff(_, _, _), do: {:error, :unverified_handoff}

  defp verify_ancestors(nil, _, _), do: :ok

  defp verify_ancestors(%{fence: fence} = local, %{fence: fence} = previous, _),
    do: Receipt.observe(local, previous)

  defp verify_ancestors(local, previous, [parent | rest]) do
    # A source that missed the open reply could not write to that journal.
    # Its imported tail must therefore still be its generation-one receipt.
    with {:ok, parent} <- Receipt.parse(parent),
         :ok <- Receipt.handoff(parent, previous, host_assertion(parent, previous, parent)) do
      verify_ancestors(local, parent, rest)
    end
  end

  defp verify_ancestors(_, _, []), do: {:error, :unverified_handoff}

  defp host_assertion(previous, successor, imported) do
    %{
      previous: previous,
      successor: successor,
      imported: imported,
      authenticated: true,
      quiescent: true,
      authority: :authenticated_host
    }
  end

  defp covered(stream, receipt) do
    initial = %{stream.cursor | next_sequence: 0, next_sample: 0}

    start =
      if stream.ack,
        do: %{
          initial
          | next_sequence: stream.ack.receipt.durable_sequence,
            next_sample: stream.ack.receipt.durable_sample
        },
        else: initial

    with true <-
           receipt.durable_sequence <= stream.cursor.next_sequence and
             receipt.durable_sample <= stream.cursor.next_sample,
         {:ok, keys} <-
           Plan.coverage(
             stream.records,
             start,
             {receipt.durable_sequence, receipt.durable_sample}
           ),
         :ok <- verify_covered(stream, keys) do
      {:ok, keys}
    else
      false -> {:error, :uncovered_receipt}
      error -> error
    end
  end

  defp verify_covered(stream, keys) do
    keys
    |> Enum.map(&Map.fetch!(stream.records, &1))
    |> Enum.group_by(& &1.path)
    |> Enum.reduce_while(:ok, &verify_covered_batch(&1, &2, stream.spec))
  end

  defp verify_covered_batch({path, expected}, :ok, spec) do
    with {:ok, actual, _} <- verify_batch(path, spec),
         by_key = Map.new(actual, &{&1.key, &1}),
         true <- Enum.all?(expected, &unchanged_record?(&1, by_key)) do
      {:cont, :ok}
    else
      _ -> {:halt, {:error, :source_record_changed}}
    end
  end

  defp unchanged_record?(record, by_key) do
    match?(%{fingerprint: fingerprint} when fingerprint == record.fingerprint, by_key[record.key])
  end

  defp persist_ack(state, name, stream, binding, receipt, keys) do
    same =
      stream.ack != nil and stream.ack.binding == binding and
        Receipt.exact_prefix?(stream.ack.receipt, receipt)

    sweep? = MapSet.member?(state.needs_sweep, name)

    unless same do
      write!(
        Path.join([state.root, name, "ack.json"]),
        MedEx.CanonicalJSON.encode(%{"binding" => binding, "receipt" => Receipt.to_map(receipt)})
      )
    end

    if same and not sweep? do
      state
    else
      reclaim_acknowledged(state, name, stream, binding, receipt, keys, sweep?)
    end
  end

  defp reclaim_acknowledged(state, name, stream, binding, receipt, keys, sweep?) do
    candidates = reclamation_candidates(state, name, stream, keys, sweep?)

    covered =
      Enum.filter(candidates, fn {_, file} -> batch_covered?(file, stream.spec, receipt) end)

    {files, bytes, paths} =
      Enum.reduce(covered, {state.files, state.bytes, MapSet.new()}, fn {key, file},
                                                                        {files, bytes, paths} ->
        File.rm!(file.path)
        {Map.delete(files, key), bytes - file.size, MapSet.put(paths, file.path)}
      end)

    if covered != [], do: sync_dir!(Path.join(state.root, name))

    records =
      Map.reject(stream.records, fn {_, metadata} -> MapSet.member?(paths, metadata.path) end)

    stream = %{stream | records: records, ack: %{binding: binding, receipt: receipt}}

    %{
      state
      | files: files,
        bytes: bytes,
        streams: Map.put(state.streams, name, stream),
        needs_sweep: MapSet.delete(state.needs_sweep, name),
        reclamation_visits: state.reclamation_visits + length(candidates)
    }
  end

  defp reclamation_candidates(state, name, _stream, _keys, true) do
    Enum.filter(state.files, fn {{stream_name, _}, _} -> stream_name == name end)
  end

  defp reclamation_candidates(state, name, stream, keys, false) do
    keys
    |> Enum.map(&{name, stream.records[&1].batch_key})
    |> Enum.uniq()
    |> Enum.map(&{&1, Map.fetch!(state.files, &1)})
  end

  defp batch_covered?(file, spec, receipt) do
    {:ok, records, _} = verify_batch(file.path, spec)
    last = List.last(records)

    elem(last.ending, 0) <= receipt.durable_sequence and
      elem(last.ending, 1) <= receipt.durable_sample
  end

  defp read_source_batch(state, name, key) do
    with %{records: records, spec: spec} <- state.streams[name],
         %{path: path} <- records[key],
         {:ok, metadata, raws} <- verify_batch(path, spec),
         true <- Enum.any?(metadata, &(&1.key == key)) do
      {:ok,
       Enum.zip(metadata, raws)
       |> Enum.drop_while(fn {record, _} -> record.key != key end)
       |> Enum.map(fn {record, raw} -> {record.key, raw} end)}
    else
      nil -> :absent
      _ -> {:error, :source_record_changed}
    end
  end

  defp verify_batch(path, spec) do
    with {:ok, %{type: :regular, size: size}} <- File.lstat(path),
         true <- size <= 262_440,
         {:ok, entries, _} <- Batch.decode(File.read!(path)),
         raws = Enum.map(entries, & &1.raw),
         {:ok, first} <- Plan.record(hd(raws), spec),
         {:ok, initial} <- StreamCursor.new(spec) do
      cursor = %{initial | next_sequence: elem(first.key, 0), next_sample: elem(first.key, 1)}
      verify_batch_records(entries, raws, spec, cursor)
    else
      _ -> {:error, :corrupt_source_batch}
    end
  rescue
    error ->
      Diagnostics.warning("spool_verify_batch", error, __STACKTRACE__)
      {:error, :corrupt_source_batch}
  end

  defp verify_batch_records(entries, raws, spec, cursor) do
    case Enum.reduce_while(entries, {:ok, [], cursor}, &verify_batch_entry(&1, &2, spec)) do
      {:ok, records, _} -> {:ok, Enum.reverse(records), raws}
      error -> error
    end
  end

  defp verify_batch_entry(entry, {:ok, records, cursor}, spec) do
    with {:ok, metadata} <- Plan.record(entry.raw, spec),
         {:ok, next} <- Plan.advance(cursor, metadata),
         true <- homogeneous?(records, metadata) do
      {:cont, {:ok, [Map.merge(metadata, Map.take(entry, [:offset, :length])) | records], next}}
    else
      _ -> {:halt, {:error, :corrupt_source_batch}}
    end
  end

  defp wake(%{subscription: %{pending: false} = registration} = state) do
    send(registration.pid, {:spool_ready, self(), registration.token})
    %{state | subscription: %{registration | pending: true}}
  end

  defp wake(state), do: state
  defp clear_subscription(%{subscription: nil} = state), do: state

  defp clear_subscription(state) do
    Process.demonitor(state.subscription.ref, [:flush])
    %{state | subscription: nil}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{subscription: %{ref: ref}} = state),
    do: {:noreply, %{state | subscription: nil}}

  def handle_info({:DOWN, _, :process, owner, _}, %{root_owner: owner, owns_lock: false} = state),
    do: {:stop, Diagnostics.shutdown_reason(:spool_lock_lost), state}

  def handle_info({:DOWN, ref, :process, _, _}, %{guardian_ref: ref}),
    do: System.halt(1)

  def handle_info({:queue_quiescent, queue, pid, token}, %{owns_lock: true} = state) do
    case state.queue_owners[queue] do
      {^pid, ref, ^token} ->
        Process.demonitor(ref, [:flush])
        {:noreply, %{state | queue_owners: Map.delete(state.queue_owners, queue)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _}, %{owns_lock: true} = state) do
    if Enum.any?(state.queue_owners, fn {_, {owner, monitor, _}} ->
         owner == pid and monitor == ref
       end),
       do: System.halt(1)

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, _}}, %{owner: port}), do: System.halt(1)

  def handle_info({:EXIT, port, _}, %{owner: port}), do: System.halt(1)

  def handle_info(_, state), do: {:noreply, state}

  defp event_generation(nil, _, _), do: :ok

  defp event_generation(previous, binding, generation) when is_map(previous) do
    with true <-
           Enum.sort(Map.keys(previous)) ==
             Enum.sort(~w(acquisition profile generation connection)),
         true <-
           Map.take(previous, ~w(acquisition profile)) ==
             Map.take(binding, ~w(acquisition profile)),
         true <- MedEx.ContractRules.id?(previous["connection"]),
         {:ok, old} <- Serialization.parse_uint64(previous["generation"]),
         true <- old > 0 and generation >= old do
      :ok
    else
      _ -> {:error, :stale_event_binding}
    end
  end

  defp event_generation(_, _, _), do: {:error, :corrupt_event_binding}

  defp valid_event?(raw, sequence, root) do
    identity = read_json(Path.join(root, "identity.json"), nil)

    with true <- is_map(identity) and identity["profile"] == "plx_spot_check",
         {:ok, wire} <- MedEx.CanonicalJSON.decode(raw, MedEx.CanonicalJSON.limits(16_384, 8192)),
         {:ok, event} <- Serialization.measurement(wire) do
      event.gateway_sequence == sequence and event.acquisition_id == identity["acquisition"] and
        event.boot_id == identity["boot"] and event.source_ref == identity["device"] and
        event.stream_id == "plx"
    else
      _ -> false
    end
  end

  defp valid_inventory?(inventory)
       when is_list(inventory) and length(inventory) <= @max_records do
    Enum.all?(inventory, fn
      [id, digest] -> MedEx.ContractRules.id?(id) and MedEx.ContractRules.digest?(digest)
      _ -> false
    end) and length(Enum.uniq_by(inventory, &hd/1)) == length(inventory)
  end

  defp valid_inventory?(_), do: false

  defp record_path(root, "events", q), do: Path.join([root, "events", "#{q}.rec"])
  defp record_path(root, name, {q, sample}), do: Path.join([root, name, "#{q}-#{sample}.batch"])

  defp read_record!(path) do
    {:ok, %{type: :regular, size: size}} = File.lstat(path)
    true = size in 33..65_616
    <<digest::binary-size(32), body::binary>> = File.read!(path)
    if :crypto.hash(:sha256, body) != digest, do: raise(ArgumentError, "spool checksum mismatch")
    body
  end

  def read_json(path, default) do
    limit = Metadata.limit(path)

    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size <= limit ->
        read_metadata!(path, limit)

      {:error, :enoent} ->
        default

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: path

      _ ->
        raise ArgumentError, "unsafe metadata path or size"
    end
  end

  defp write!(path, bytes) do
    tmp = stage!(path, bytes)

    try do
      File.rename!(tmp, path)
      sync_dir!(Path.dirname(path))
    after
      File.rm(tmp)
    end
  end

  defp link_record!(path, bytes) do
    case MedEx.Storage.File.install_immutable(Path.dirname(path), Path.basename(path), bytes,
           namespace: :spool,
           max_bytes: 262_440
         ) do
      :ok -> :ok
      {:error, :immutable_conflict} -> raise ArgumentError, "immutable spool conflict"
      {:error, {:not_committed, reason}} when is_atom(reason) ->
        raise File.Error, reason: reason, action: "install spool record", path: path
      {:error, _} -> raise ArgumentError, "spool install outcome unknown"
    end
  end

  defp stage!(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    fd =
      case :file.open(tmp, [:write, :raw, :binary, :exclusive]) do
        {:ok, fd} -> fd
        {:error, reason} -> raise File.Error, reason: reason, action: "open spool stage", path: tmp
      end

    result =
      try do
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- :file.write(fd, bytes),
             do: :file.sync(fd)
      catch
        kind, reason ->
          Diagnostics.warning("spool_stage", reason, __STACKTRACE__)
          {:error, kind}
      end

    case {result, :file.close(fd)} do
      {:ok, :ok} -> tmp
      {{:error, reason}, :ok} ->
        File.rm(tmp)
        raise File.Error, reason: reason, action: "stage spool record", path: tmp
      {_, {:error, reason}} ->
        raise File.Error, reason: reason, action: "close spool stage", path: tmp
    end
  end

  defp sync_dir!(dir) do
    :ok = MedEx.Storage.File.sync_directory(dir)
  end

  defp lock(root) do
    case System.find_executable("flock") do
      nil ->
        {:error, :flock_required}

      executable ->
        args = [
          "-n",
          "--no-fork",
          Path.join(root, "spool.lock"),
          "sh",
          "-c",
          "echo locked && IFS= read -r release"
        ]

        port =
          Port.open({:spawn_executable, String.to_charlist(executable)}, [
            :binary,
            :exit_status,
            :use_stdio,
            args: Enum.map(args, &String.to_charlist/1)
          ])

        receive do
          {^port, {:data, "locked\n"}} -> {:ok, port}
          {^port, {:exit_status, _}} -> {:error, :spool_already_owned}
        after
          5_000 ->
            close_port(port)
            {:error, :spool_lock_timeout}
        end
    end
  end

  defp close_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # A killed root must not close flock while an admitted queue is still in IO.
  # The independent custodian releases only after the root proves retirement.
  defp transfer_lock(port) do
    root = self()
    token = make_ref()

    guardian =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        root_ref = Process.monitor(root)
        send(root, {:spool_guardian_ready, self()})

        receive do
          {:own_spool, ^root, ^port} ->
            :erlang.link(port)
            send(root, {:spool_guardian_owned, self()})
            guard_lock(root, root_ref, port, token)

          {:DOWN, ^root_ref, :process, ^root, _} ->
            System.halt(1)
        after
          1_000 -> System.halt(1)
        end
      end)

    ref = Process.monitor(guardian)

    receive do
      {:spool_guardian_ready, ^guardian} -> :ok
    after
      1_000 -> System.halt(1)
    end

    true = Port.connect(port, guardian)
    :erlang.unlink(port)
    send(guardian, {:own_spool, root, port})

    receive do
      {:spool_guardian_owned, ^guardian} -> {guardian, ref, token}
    after
      1_000 -> System.halt(1)
    end
  end

  defp guard_lock(root, ref, port, token) do
    receive do
      {:release_spool, ^root, ^token} ->
        Process.demonitor(ref, [:flush])
        true = Port.command(port, "release\n")
        await_lock_release(port, root, token)

      {:DOWN, ^ref, :process, ^root, _} ->
        System.halt(1)

      {^port, {:exit_status, _}} ->
        System.halt(1)

      {:EXIT, ^port, _} ->
        System.halt(1)

      _ ->
        guard_lock(root, ref, port, token)
    end
  end

  defp await_lock_release(port, root, token) do
    receive do
      {^port, {:exit_status, 0}} -> send(root, {:spool_released, token})
      {^port, {:exit_status, _}} -> System.halt(1)
      {:EXIT, ^port, :normal} -> await_lock_release(port, root, token)
      _ -> await_lock_release(port, root, token)
    after
      1_000 -> System.halt(1)
    end
  end

  defp release_lock(state) do
    send(state.guardian, {:release_spool, self(), state.guardian_token})

    receive do
      {:spool_released, token} when token == state.guardian_token ->
        Process.demonitor(state.guardian_ref, [:flush])
        :ok

      {:DOWN, ref, :process, _, _} when ref == state.guardian_ref ->
        System.halt(1)
    after
      1_000 -> System.halt(1)
    end
  end

  def terminate(_, %{owns_lock: true} = state) do
    deadline = System.monotonic_time(:millisecond) + 30_000
    Enum.each(state.queue_owners, &retire_queue(&1, deadline))
    release_lock(state)
  end

  def terminate(_, state), do: queue_quiescent(state)

  # All storage calls are synchronous and descriptors close before terminate.
  # A bare DOWN, including :kill during dirty IO, cannot provide this proof.
  defp queue_quiescent(state) do
    send(state.root_owner, {:queue_quiescent, state.queue, self(), state.queue_token})
    :ok
  end

  defp retire_queue({queue, {pid, ref, token}}, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: System.halt(1)

    try do
      GenServer.stop(pid, :shutdown, remaining)
    catch
      :exit, _ -> :ok
    end

    receive do
      {:queue_quiescent, ^queue, ^pid, ^token} -> Process.demonitor(ref, [:flush])
      {:DOWN, ^ref, :process, ^pid, _} -> System.halt(1)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> System.halt(1)
    end
  end

  defp event_capacity_exceeded?(state, bytes),
    do: state.bytes + byte_size(bytes) + 32 > state.limit or map_size(state.files) >= @max_records

  defp valid_seal?(state, binding, inventory, saved, files) do
    binding == state.events_binding and is_map(binding) and valid_inventory?(inventory) and
      (saved == nil or saved == inventory) and
      Enum.all?(Enum.with_index(inventory), fn {entry, q} ->
        seal_entry?(state, inventory, saved, entry, q)
      end) and
      Enum.all?(files, fn {{_, q}, _} -> q < length(inventory) end)
  end

  defp seal_entry?(state, inventory, saved, entry, q) do
    case state.files[{"events", q}] do
      nil ->
        saved == inventory

      file ->
        verified_seal_entry?(state, file, entry, q)
    end
  end

  defp trusted_ancestor(path, uid) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:cont, :ok}

      {:ok, %{type: :directory, uid: owner, mode: mode}} ->
        # A root-owned sticky system temporary directory cannot rename this user's entries.
        trusted =
          owner in [0, uid] and
            (band(mode, 0o022) == 0 or (owner == 0 and band(mode, 0o1000) != 0))

        if trusted, do: {:cont, :ok}, else: {:halt, {:error, :unsafe_spool_root}}

      _ ->
        {:halt, {:error, :unsafe_spool_root}}
    end
  end

  defp load_record(root, name, dir, file, acc, total) do
    path = Path.join(dir, file)
    {:ok, %{type: :regular, size: size}} = File.lstat(path)
    key = file_key(name, file)

    count =
      if name == "events" do
        body = read_record!(path)
        true = valid_event?(body, key, root)
        1
      else
        true = size <= 262_440
        {:ok, entries, _} = Batch.decode(File.read!(path))
        # Confirm a surviving exclusive install whose directory barrier was unknown.
        {:ok, fd} = :file.open(String.to_charlist(path), [:read, :raw, :binary])

        try do
          :ok = :file.sync(fd)
        after
          :file.close(fd)
        end

        length(entries)
      end

    {Map.put(acc, {name, key}, %{path: path, size: size, count: count}), total + size}
  end

  defp load_stream_records(root, name, all, total) do
    dir = Path.join(root, name)

    with :ok <- File.mkdir_p(dir),
         {:ok, stat} <- File.lstat(dir),
         true <- stat.type == :directory,
         :ok <- MedEx.Storage.File.sync_directory(root) do
      files = File.ls!(dir)

      # Only recognizable uncommitted staging files are removable; all installed evidence is retained.
      :ok =
        clean_staging(
          dir,
          ~r/\A(?:(?:descriptor|source|ack|binding|seal)\.json|[0-9]+(?:-[0-9]+)?\.(?:batch|rec)(?:\.receipt)?)\.tmp\.[A-Za-z0-9_-]{16}\z/
        )

      extension = if name == "events", do: ".rec", else: ".batch"

      if name != "events" and Enum.any?(files, &String.ends_with?(&1, ".rec")),
        do: raise(ArgumentError, "obsolete waveform queue")

      entries = Enum.filter(files, &String.ends_with?(&1, extension))
      if map_size(all) + length(entries) > @max_records, do: throw(:spool_metadata_limit)

      {records, bytes} =
        Enum.reduce(entries, {all, total}, fn file, {acc, count} ->
          load_record(root, name, dir, file, acc, count)
        end)

      # A previous owner may have died after linking and before its batch barrier.
      if entries != [], do: sync_dir!(dir)
      {:cont, {:ok, records, bytes}}
    else
      _ -> {:halt, {:error, :unsafe_spool_path}}
    end
  end

  defp record_covered?(base, visited, key, metadata) do
    case Plan.advance(
           %{base | next_sequence: elem(key, 0), next_sample: elem(key, 1)},
           metadata
         ) do
      {:ok, ending} ->
        MapSet.member?(visited, key) or
          (ending.next_sequence <= base.next_sequence and
             ending.next_sample <= base.next_sample)

      _ ->
        false
    end
  end

  defp check_activation_progress(old, receipt, handoff, generation, previous_gen) do
    if old.receipt.fence == receipt.fence do
      Receipt.observe(old.receipt, receipt)
    else
      if generation > previous_gen,
        do: verify_handoff(old.receipt, receipt, handoff),
        else: {:error, :unverified_handoff}
    end
  end

  defp read_metadata!(path, limit) do
    File.open!(path, [:read, :raw, :binary], fn fd ->
      with {:ok, info} <- :file.read_file_info(fd),
           %{type: :regular, size: size} when size <= limit <- File.Stat.from_record(info),
           {:ok, bytes} when byte_size(bytes) == size <- :file.read(fd, size + 1) do
        Metadata.decode!(bytes, limit)
      else
        {:error, reason} -> raise File.Error, reason: reason, action: "read", path: path
        _ -> raise ArgumentError, "metadata changed or invalid"
      end
    end)
  end

  defp verified_seal_entry?(state, file, entry, q) do
    raw = read_record!(file.path)

    with true <- valid_event?(raw, q, state.root), {:ok, event} <- JSON.decode(raw) do
      entry == [event["event_id"], Serialization.digest(event)]
    else
      _ -> false
    end
  end
end
