defmodule MedFabric.Exam.DeviceRootLock do
  @moduledoc "Exclusive service-owned root, immutable deployment identity and local effect gates. Lock loss is fail-stop."
  use GenServer, shutdown: 35_000
  alias MedEx.Storage.EffectiveUID
  alias MedFabric.Exam.{ChunkReclamation, LogPrivacy}
  alias MedFabric.Exam.DeviceRootLock.{Control, Filesystem, Gate, Ledger}

  @doc "Verify that a capture path and its ancestors satisfy local trust rules."
  defdelegate trusted_path(path), to: Filesystem

  def start_link(opts) do
    case GenServer.start_link(__MODULE__, {self(), opts}, name: Keyword.fetch!(opts, :name)) do
      {:error, {:shutdown, reason}} -> {:error, reason}
      result -> result
    end
  end

  def gate(pid, key), do: GenServer.call(pid, {:gate, key}, 5_000)
  def release(pid, key), do: GenServer.call(pid, {:release, key}, 5_000)
  def recover_gate(pid, key), do: GenServer.call(pid, {:recover_gate, key}, 5_000)
  def settle_gate(pid, key, prefix), do: GenServer.call(pid, {:settle_gate, key, prefix}, 5_000)
  # Called by the current gate owner after SDK recovery proves no identity
  # under its attempt lock. Files remain retained until quiescent maintenance.
  def unpublished_quiescent(pid, key, fence),
    do: GenServer.call(pid, {:unpublished_quiescent, key, fence}, 5_000)

  def reconciled(pid), do: GenServer.call(pid, :reconciled, 5_000)

  @doc "Bounded quiescent maintenance; unknown cleanup retains the exclusive claim."
  def maintain(context) do
    owner = context.root_owner

    with {:ok, token} <- GenServer.call(owner, :begin_maintenance, 5_000) do
      finish_maintenance(owner, token, ChunkReclamation.run(context, token))
    end
  rescue
    error ->
      LogPrivacy.failure("chunk_reclamation", error, __STACKTRACE__)
      {:error, :maintenance_unknown}
  catch
    :exit, _ -> {:error, :maintenance_unknown}
  end

  defp finish_maintenance(owner, token, {:ok, _}),
    do: GenServer.call(owner, {:maintenance_done, token}, 5_000)

  defp finish_maintenance(owner, token, {:error, :unaccounted_artifacts} = result) do
    with :ok <- GenServer.call(owner, {:maintenance_done, token}, 5_000), do: result
  end

  defp finish_maintenance(_, _, result), do: result

  def maintenance_current?(pid, token),
    do: GenServer.call(pid, {:maintenance_current, token}, 5_000)

  def begin_open(pid, key, ingress, bind),
    do: GenServer.call(pid, {:begin_open, key, ingress, bind}, 5_000)

  def retry_open(pid, key, prior, bind),
    do: GenServer.call(pid, {:retry_open, key, prior, bind}, 5_000)

  def admit_effect(pid, key, authorization),
    do: GenServer.call(pid, {:admit_effect, key, authorization}, 5_000)

  def remember_handoff(pid, key, prefix),
    do: GenServer.call(pid, {:remember_handoff, key, prefix}, 5_000)

  def handoff(pid, key, fence), do: GenServer.call(pid, {:handoff, key, fence}, 5_000)

  def poison(pid, key), do: GenServer.call(pid, {:poison, key}, 5_000)

  def bind_connection(pid, key, connection, socket),
    do: GenServer.call(pid, {:bind_connection, key, connection, socket}, 5_000)

  def current_connection?(pid, key, connection),
    do: GenServer.call(pid, {:current_connection, key, connection}, 5_000)

  def invalidate_connection(pid, key),
    do: GenServer.call(pid, {:invalidate_connection, key}, 5_000)

  def init({caller, opts}) do
    Process.flag(:trap_exit, true)

    case initialize(opts) do
      {:stop, reason} ->
        Process.unlink(caller)
        {:stop, {:shutdown, reason}}

      {:ok, state} ->
        {:ok, Map.put(state, :creator, caller)}
    end
  end

  defp initialize(opts) do
    root = Path.expand(Keyword.fetch!(opts, :root))
    uuid = Keyword.fetch!(opts, :deployment_uuid)

    with {:ok, budgets} <- Ledger.quotas(opts),
         {:ok, uid} <- EffectiveUID.resolve(),
         existed = File.exists?(root),
         :ok <- File.mkdir_p(root),
         :ok <- if(existed, do: :ok, else: File.chmod(root, 0o700)),
         :ok <- Filesystem.trusted_path(root, uid),
         {:ok, root_identity} <- Filesystem.root_identity(root),
         :ok <- Filesystem.identity(root, uuid, uid),
         {:ok, marker_identity} <-
           Filesystem.secure_file_identity(Path.join(root, "deployment-v4.json"), uid),
         {:ok, lock_identity} <- Filesystem.ensure_lock_file(root, uid),
         executable when is_binary(executable) <- System.find_executable("flock") do
      path = Path.join(root, "capture-service.lock")

      port =
        Port.open({:spawn_executable, String.to_charlist(executable)}, [
          :binary,
          :exit_status,
          :use_stdio,
          {:args,
           Enum.map(
             [
               "--nonblock",
               "--no-fork",
               path,
               "sh",
               "-c",
               "echo locked && IFS= read -r release && test \"$release\" = release"
             ],
             &String.to_charlist/1
           )}
        ])

      receive do
        {^port, {:data, "locked\n"}} ->
          if EffectiveUID.resolve() == {:ok, uid} and
               Filesystem.root_identity(root) == {:ok, root_identity} and
               Filesystem.trusted_path(root, uid) == :ok and
               Filesystem.secure_file_identity(path, uid) == {:ok, lock_identity} and
               Filesystem.secure_file_identity(Path.join(root, "deployment-v4.json"), uid) ==
                 {:ok, marker_identity} do
            {guardian, guardian_ref, guardian_token} = transfer_root_lock(port)

            {:ok,
             %{
               guardian: guardian,
               guardian_ref: guardian_ref,
               guardian_token: guardian_token,
               consumers: %{},
               unsafe_consumer: false,
               root: root,
               uuid: uuid,
               uid: uid,
               root_identity: root_identity,
               lock_identity: lock_identity,
               marker_identity: marker_identity,
               port: port,
               token: make_ref(),
               gates: %{},
               openings: %{},
               handoffs: %{},
               maintenance: nil,
               reconciled: false,
               last_maintenance: nil,
               connections: %{},
               permits: %{},
               sessions: %{},
               latest: %{},
               allocation_epoch: 0,
               resources: %{},
               jobs: %{},
               playbacks: %{},
               preview: nil,
               quotas: budgets
             }}
          else
            if Port.info(port), do: Port.close(port)
            {:stop, :untrusted_artifact_root}
          end

        {^port, {:exit_status, _}} ->
          {:stop, :artifact_root_in_use}
      after
        5_000 ->
          if Port.info(port), do: Port.close(port)
          {:stop, :artifact_lock_timeout}
      end
    else
      {:error, reason} -> {:stop, reason}
      _ -> {:stop, :root_lock_unavailable}
    end
  end

  def register_latest(pid, bind, owner),
    do: GenServer.call(pid, {:register_latest, bind, owner}, 1_000)

  def unregister_latest(pid, id), do: GenServer.call(pid, {:unregister_latest, id}, 1_000)

  def handle_call({:register_latest, bind, owner}, _, s) do
    assert_root_trusted!(s)

    if :ets.whereis(:mf_live_ecg) == :undefined,
      do:
        :ets.new(:mf_live_ecg, [
          :named_table,
          :set,
          :public,
          write_concurrency: true,
          read_concurrency: true
        ])

    s = drop_latest(s, bind.id)

    if map_size(s.latest) < 64 and is_pid(owner) do
      key = {bind.id, bind.generation, bind.connection}
      token = make_ref()
      timer = Process.send_after(self(), {:latest_expire, key, token}, 30_000)
      row = %{owner: owner, ref: Process.monitor(owner), timer: timer, token: token}
      :ets.insert(:mf_live_ecg, {key, owner, System.monotonic_time(:millisecond) + 30_000, nil})
      {:reply, :ok, %{s | latest: Map.put(s.latest, key, row)}}
    else
      {:reply, {:error, :latest_capacity}, s}
    end
  end

  def handle_call({:unregister_latest, id}, _, s), do: {:reply, :ok, drop_latest(s, id)}

  def handle_call({:admit_source, id, owner}, _, s) do
    assert_root_trusted!(s)

    if Ledger.source_eligible?(s, id, owner) do
      next =
        if Map.has_key?(s.sessions, id),
          do: s,
          else:
            put_in(s.sessions[id], %{owner: owner, ref: Process.monitor(owner), confirmed: false})

      {:reply, :ok, next}
    else
      {:reply, {:error, :root_source_capacity}, s}
    end
  end

  def handle_call({:confirm_source, id}, {owner, _}, s) do
    case s.sessions[id] do
      nil ->
        {:reply, {:error, :source_reservation_missing}, s}

      prior ->
        Process.demonitor(prior.ref, [:flush])

        {:reply, :ok,
         put_in(s.sessions[id], %{owner: owner, ref: Process.monitor(owner), confirmed: true})}
    end
  end

  def handle_call({:abandon_source, id}, {owner, _}, s) do
    case s.sessions[id] do
      %{owner: ^owner, confirmed: false, ref: ref} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{s | sessions: Map.delete(s.sessions, id)}}

      _ ->
        {:reply, :ok, s}
    end
  end

  def handle_call({:source_quiescent, id}, _, s) do
    if Ledger.source_quiescent?(s, id) do
      demonitor_owner(s.sessions[id])
      {:reply, :ok, drop_latest(%{s | sessions: Map.delete(s.sessions, id)}, id)}
    else
      {:reply, {:error, :prior_effect_not_quiescent}, s}
    end
  end

  def handle_call(:allocation_context, _, s) do
    assert_root_trusted!(s)
    {:reply, {:ok, s.root, s.token, s.allocation_epoch}, s}
  end

  def handle_call({:control_permit, ids, class}, {owner, _}, s) do
    assert_root_trusted!(s)

    if Control.valid_request?(ids, class) and Control.capacity?(s, class, ids) and
         Port.info(s.port) != nil do
      token = make_ref()

      permit = %{
        owner: owner,
        ref: Process.monitor(owner),
        ids: MapSet.new(ids),
        class: class,
        poisoned: false
      }

      {:reply, {:ok, token}, put_in(s.permits[token], permit)}
    else
      {:reply, {:error, :control_busy}, s}
    end
  end

  def handle_call({:control_returned, token}, {owner, _}, s) do
    case Control.release(s.permits, token, owner) do
      {:ok, ref, permits} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{s | permits: permits}}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call(
        {:reserve_resources, id, fence, bytes, entries, token, epoch, disk_bytes, disk_entries,
         purpose},
        {owner, _},
        s
      ) do
    assert_root_trusted!(s)

    request = %{
      id: id,
      fence: fence,
      bytes: bytes,
      entries: entries,
      token: token,
      epoch: epoch,
      disk_bytes: disk_bytes,
      disk_entries: disk_entries,
      purpose: purpose
    }

    reply_reserve_resources(s, owner, request)
  end

  def handle_call({:resources_quiescent, fence}, {owner, _}, s) do
    case s.resources[fence] do
      %{owner: ^owner, ref: ref} ->
        Process.demonitor(ref, [:flush])

        {:reply, :ok,
         %{
           s
           | resources: Map.delete(s.resources, fence),
             allocation_epoch: s.allocation_epoch + 1
         }}

      nil ->
        {:reply, :ok, s}

      _ ->
        {:reply, {:error, :resource_owner_required}, s}
    end
  end

  def handle_call({:verification_slot, id, token, epoch, disk_bytes, disk_entries}, {owner, _}, s) do
    assert_root_trusted!(s)

    prior = s.jobs[id]
    alive = not is_nil(prior) and Process.alive?(prior.owner)

    case Ledger.verification(s, id, token, epoch, disk_bytes, disk_entries, alive) do
      :ok ->
        next = track_consumer(s, owner)
        {:reply, :ok, put_in(next.jobs[id], %{owner: owner, ref: Process.monitor(owner)})}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call({:verification_retired, id, owner}, _, s) do
    tracked =
      Map.has_key?(s.consumers, owner) or
        Enum.any?(s.gates, fn {_, v} -> v.owner == owner end) or
        Enum.any?(s.resources, fn {_, v} -> v.owner == owner end) or
        Enum.any?(s.permits, fn {_, v} -> v.owner == owner end)

    {:reply, is_nil(s.jobs[id]) and not tracked and not Process.alive?(owner), s}
  end

  def handle_call({:acquire_playback, token, deadline}, {owner, _}, s) do
    assert_root_trusted!(s)

    if is_nil(s.maintenance) and is_reference(token) and is_integer(deadline) and
         System.monotonic_time(:millisecond) < deadline and
         map_size(s.playbacks) < 2 and
         Enum.all?(s.playbacks, fn {_, v} -> v.owner != owner end) and
         Ledger.memory_fits?(s, :playback, map_size(s.playbacks)) do
      {:reply, :ok, put_in(s.playbacks[token], %{owner: owner, ref: Process.monitor(owner)})}
    else
      {:reply, {:error, :playback_busy}, s}
    end
  end

  def handle_call({:verification_done, id}, {owner, _}, s) do
    case s.jobs[id] do
      %{owner: ^owner, ref: ref} ->
        Process.demonitor(ref, [:flush])

        {:reply, :ok,
         %{s | jobs: Map.delete(s.jobs, id), allocation_epoch: s.allocation_epoch + 1}}

      _ ->
        {:reply, {:error, :verification_owner_required}, s}
    end
  end

  def handle_call(:preview_slot, {owner, _}, %{preview: nil} = s) do
    assert_root_trusted!(s)
    token = make_ref()

    {:reply, {:ok, token},
     %{s | preview: %{token: token, owner: owner, ref: Process.monitor(owner)}}}
  end

  def handle_call(:preview_slot, _, s), do: {:reply, {:error, :preview_busy}, s}

  def handle_call(
        {:preview_done, token},
        {owner, _},
        %{preview: %{token: token, owner: owner, ref: ref}} = s
      ) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, %{s | preview: nil}}
  end

  def handle_call({:preview_done, _}, _, s), do: {:reply, {:error, :preview_owner_required}, s}

  def handle_call({operation, path}, {consumer, _}, s)
      when operation in [:med_ex_root_ownership, :med_ex_read_root_ownership] do
    inside =
      is_binary(path) and Path.expand(path) == path and
        (path == s.root or String.starts_with?(path, s.root <> "/"))

    cond do
      not trusted_root?(s) ->
        System.halt(1)

      not inside ->
        {:reply, {:error, :root_ownership_lost}, s}

      true ->
        next = if operation == :med_ex_root_ownership, do: track_consumer(s, consumer), else: s
        {:reply, {:ok, %{root: s.root, token: s.token}}, next}
    end
  end

  def handle_call(:reconciled, _, s) do
    assert_root_trusted!(s)
    {:reply, :ok, %{s | reconciled: true}}
  end

  def handle_call(:begin_maintenance, {owner, _}, s) do
    assert_root_trusted!(s)
    now = System.monotonic_time(:millisecond)

    if Ledger.maintenance_eligible?(s, now) do
      token = make_ref()
      claim = %{owner: owner, token: token, ref: Process.monitor(owner)}
      {:reply, {:ok, token}, %{s | maintenance: claim, last_maintenance: now}}
    else
      {:reply, {:error, :maintenance_busy}, s}
    end
  end

  def handle_call({:maintenance_current, token}, {owner, _}, s) do
    assert_root_trusted!(s)
    {:reply, match?(%{owner: ^owner, token: ^token}, s.maintenance), s}
  end

  def handle_call({:maintenance_done, token}, {owner, _}, s) do
    case s.maintenance do
      %{owner: ^owner, token: ^token, ref: ref} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{s | maintenance: nil, allocation_epoch: s.allocation_epoch + 1}}

      _ ->
        {:reply, {:error, :maintenance_owner_required}, s}
    end
  end

  def handle_call({:begin_open, key, ingress, bind}, {caller, _}, s) do
    assert_root_trusted!(s)

    incoming = %{
      owner: ingress,
      caller: caller,
      connection: bind.connection,
      generation: bind.generation
    }

    gate = s.gates[key]
    alive = not is_nil(gate) and Process.alive?(gate.owner)

    case Gate.begin_open(gate, s.openings[key], incoming, alive) do
      {:ok, gate} when is_nil(s.maintenance) ->
        opening = Map.put(incoming, :ref, Process.monitor(caller))
        next = %{s | openings: Map.put(s.openings, key, opening)}
        next = if gate, do: put_in(next.gates[key], gate), else: next
        {:reply, :ok, next}

      {:error, reason} ->
        {:reply, {:error, reason}, s}

      _ ->
        {:reply, {:error, :root_maintenance}, s}
    end
  end

  def handle_call({:retry_open, key, prior, bind}, {caller, _}, s) do
    case s.openings[key] do
      %{owner: ^prior, caller: ^caller, connection: connection, ref: ref}
      when connection == bind.connection ->
        if Process.alive?(prior) do
          {:reply, {:error, :prior_owner_alive}, s}
        else
          Process.demonitor(ref, [:flush])
          # Actual owner DOWN permits retrying admission, never clearing a gate.
          # The successor must still reconcile the poisoned storage ownership.
          {:reply, :ok, %{s | openings: Map.delete(s.openings, key)}}
        end

      nil ->
        {:reply, :ok, s}

      _ ->
        {:reply, {:error, :stream_open_busy}, s}
    end
  end

  def handle_call({:admit_effect, key, authorization}, {owner, _}, s) do
    assert_root_trusted!(s)

    result =
      if key == {authorization.id, authorization.stream},
        do:
          Gate.admit(
            s.gates[key],
            s.openings[key],
            authorization,
            owner,
            System.monotonic_time(:millisecond)
          ),
        else: {:error, :effect_identity_changed}

    case result do
      {:ok, gate} when is_nil(s.maintenance) ->
        {:reply, :ok, put_in(s.gates[key], gate)}

      {:error, reason} ->
        {:reply, {:error, {:not_committed, reason}}, s}

      _ ->
        {:reply, {:error, {:not_committed, :root_maintenance}}, s}
    end
  end

  def handle_call({:remember_handoff, {id, name} = key, prefix}, {owner, _}, s) do
    expected = Path.join([s.root, "acquisitions-v4", MedEx.Serialization.sha256(id), name]) <> "/"

    if match?(%{owner: ^owner}, s.gates[key]) and
         verified_quiescence?(prefix.provenance, s, prefix, expected) do
      # Only the currently active acquisition's two stream snapshots are hot.
      # Older immutable files remain on disk and use verified cold recovery.
      keep = Map.reject(s.handoffs, fn {{other, _}, _} -> other != id end)
      {:reply, :ok, %{s | handoffs: Map.put(keep, key, prefix)}}
    else
      {:reply, {:error, :unverified_quiescence}, s}
    end
  end

  def handle_call({:handoff, key, fence}, _, s) do
    result =
      case s.handoffs[key] do
        %{fence: ^fence} = prefix -> prefix
        _ -> nil
      end

    {:reply, result, s}
  end

  def handle_call({:bind_connection, key, connection, socket}, {pid, _}, s) do
    case s.gates[key] do
      %{owner: ^pid, ref: gate_ref, poisoned: false} = gate ->
        opening = s.openings[key]
        if opening, do: Process.demonitor(opening.ref, [:flush])
        generation = if opening, do: opening.generation, else: Map.get(gate, :generation)
        s = %{s | openings: Map.delete(s.openings, key)}
        gate = Map.merge(gate, %{retiring: false, connection: connection, generation: generation})
        s = put_in(s.gates[key], gate)
        if s.connections[key], do: Process.demonitor(s.connections[key].ref, [:flush])

        {:reply, :ok,
         put_in(s.connections[key], %{
           connection: connection,
           gate_ref: gate_ref,
           socket: socket,
           ref: Process.monitor(socket)
         })}

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  def handle_call({:current_connection, key, connection}, _, s) do
    assert_root_trusted!(s)

    active =
      case s.connections[key] do
        %{connection: ^connection, socket: socket, gate_ref: gate_ref} ->
          Process.alive?(socket) and connection_gate_alive?(s.gates[key], gate_ref)

        _ ->
          false
      end

    {:reply, active, s}
  end

  def handle_call({:invalidate_connection, key}, {socket, _}, s) do
    case s.connections[key] do
      %{socket: ^socket, ref: ref} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{s | connections: Map.delete(s.connections, key)}}

      _ ->
        {:reply, :ok, s}
    end
  end

  def handle_call({:gate, key}, {pid, _}, s) do
    assert_root_trusted!(s)

    if s.maintenance do
      {:reply, {:error, :root_maintenance}, s}
    else
      reply_gate(s, key, pid)
    end
  end

  def handle_call({:recover_gate, key}, {pid, _}, s) do
    case s.gates[key] do
      %{owner: owner, ref: ref, poisoned: true} = gate ->
        if owner == pid or not Process.alive?(owner) do
          Process.demonitor(ref, [:flush])

          {:reply, :ok,
           put_in(s.gates[key], Gate.recovered_owner(gate, pid, Process.monitor(pid)))}
        else
          {:reply, {:error, :prior_owner_alive}, s}
        end

      _ ->
        {:reply, {:error, :recovery_not_required}, s}
    end
  end

  def handle_call(
        {:settle_gate, {id, name} = key, %MedEx.Storage.RecoveredPrefix{} = prefix},
        {pid, _},
        s
      ) do
    expected =
      Path.join([s.root, "acquisitions-v4", MedEx.Serialization.sha256(id), name]) <>
        "/"

    proof = prefix.provenance

    case s.gates[key] do
      %{owner: ^pid} = gate ->
        if verified_quiescence?(proof, s, prefix, expected) do
          {:reply, :ok,
           %{
             put_in(s.gates[key], %{gate | poisoned: false})
             | resources: Map.delete(s.resources, prefix.fence),
               allocation_epoch: s.allocation_epoch + 1
           }}
        else
          {:reply, {:error, :unverified_quiescence}, s}
        end

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  def handle_call({:settle_gate, key, nil}, {owner, _}, s) do
    case s.gates[key] do
      %{owner: ^owner, poisoned: false} -> {:reply, :ok, s}
      _ -> {:reply, {:error, :unverified_quiescence}, s}
    end
  end

  def handle_call({:settle_gate, _, _}, _, s), do: {:reply, {:error, :unverified_quiescence}, s}

  def handle_call({:unpublished_quiescent, {id, _} = key, fence}, {owner, _}, s) do
    resource = s.resources[fence]

    allowed =
      is_nil(resource) or
        (resource.id == id and (resource.owner == owner or not Process.alive?(resource.owner)))

    case s.gates[key] do
      %{owner: ^owner} = gate when allowed ->
        if resource, do: Process.demonitor(resource.ref, [:flush])
        next = put_in(s.gates[key], %{gate | poisoned: false})

        {:reply, :ok,
         %{
           next
           | resources: Map.delete(s.resources, fence),
             allocation_epoch: s.allocation_epoch + 1
         }}

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  def handle_call({:poison, key}, {pid, _}, s) do
    case s.gates[key] do
      %{owner: ^pid, ref: ref} = gate ->
        s = put_in(s.gates[key], Gate.poison(gate))
        {:reply, :ok, %{s | connections: drop_connections(s.connections, ref)}}

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  def handle_call({:release, key}, {pid, _}, s) do
    case s.gates[key] do
      %{owner: ^pid, ref: ref, poisoned: false} ->
        Process.demonitor(ref, [:flush])
        if opening = s.openings[key], do: Process.demonitor(opening.ref, [:flush])
        next = %{s | gates: Map.delete(s.gates, key), openings: Map.delete(s.openings, key)}
        {:reply, :ok, next}

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  defp reply_reserve_resources(s, owner, r) do
    case Ledger.reservation(s, owner, r) do
      :ok ->
        value = %{
          id: r.id,
          owner: owner,
          ref: Process.monitor(owner),
          bytes: r.bytes,
          entries: r.entries,
          active: true
        }

        {:reply, :ok, put_in(s.resources[r.fence], value)}

      error ->
        {:reply, error, s}
    end
  end

  defp reply_gate(s, key, pid) do
    case Gate.acquire(s.gates[key], pid) do
      :new ->
        demonitor_owner(s.connections[key])
        s = %{s | connections: Map.delete(s.connections, key)}
        gate = Gate.new(pid, Process.monitor(pid))
        {:reply, :ok, put_in(s.gates[key], gate)}

      :owned ->
        {:reply, :ok, s}

      {:error, reason} ->
        {:reply, {:error, reason}, s}
    end
  end

  defp demonitor_owner(%{ref: ref}), do: Process.demonitor(ref, [:flush])
  defp demonitor_owner(nil), do: :ok

  defp cancel_openings(s, ref) do
    Enum.reduce(s.openings, s, fn
      {key, %{ref: ^ref}}, acc -> cancel_opening(acc, key)
      _, acc -> acc
    end)
  end

  defp cancel_opening(s, key) do
    next = %{s | openings: Map.delete(s.openings, key)}
    if gate = s.gates[key], do: put_in(next.gates[key], Gate.poison(gate)), else: next
  end

  defp drop_latest(s, id) do
    {gone, keep} = Enum.split_with(s.latest, fn {key, _} -> elem(key, 0) == id end)

    Enum.each(gone, fn {key, row} ->
      Process.demonitor(row.ref, [:flush])
      Process.cancel_timer(row.timer)
      :ets.select_delete(:mf_live_ecg, [{{key, row.owner, :_, :_}, [], [true]}])
    end)

    %{s | latest: Map.new(keep)}
  end

  def handle_info({:release_playback, owner, token}, s),
    do: {:noreply, release_playback(s, owner, token)}

  def handle_info({:latest_expire, key, token}, s) do
    case s.latest[key] do
      %{token: ^token} = row ->
        {:noreply, expire_latest(s, key, token, row)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{guardian_ref: ref}) do
    # The holder can never disappear while this VM continues writing.
    System.halt(1)
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, s) do
    s = s |> consumer_down(ref, pid, reason) |> playback_down(ref, pid)
    ids = for {key, row} <- s.latest, row.ref == ref, do: elem(key, 0)
    s = Enum.reduce(ids, s, &drop_latest(&2, &1))

    s = cancel_openings(s, ref)

    {:noreply,
     %{
       s
       | connections: drop_connections(s.connections, ref),
         permits: Control.owner_down(s.permits, ref),
         gates:
           Map.new(s.gates, fn {k, v} ->
             {k, if(v.ref == ref, do: Gate.poison(v), else: v)}
           end)
     }}
  end

  def handle_info({port, {:exit_status, _}}, %{port: port} = s) do
    System.halt(1)
    {:stop, :root_ownership_lost, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  # Explicit release precedes a normal terminal reply. An active gate must
  # still belong to this binding and have a live, unpoisoned owner.
  def admit_source(pid, id, owner), do: GenServer.call(pid, {:admit_source, id, owner}, 1_000)
  def source_quiescent(pid, id), do: GenServer.call(pid, {:source_quiescent, id}, 1_000)

  def confirm_source(pid, id), do: GenServer.call(pid, {:confirm_source, id}, 1_000)
  def abandon_source(pid, id), do: GenServer.call(pid, {:abandon_source, id}, 1_000)

  def acquire_control(pid, ids, class),
    do: GenServer.call(pid, {:control_permit, ids, class}, 1_000)

  def return_control(pid, token) do
    result = GenServer.call(pid, {:control_returned, token}, 1_000)
    if result != :ok, do: LogPrivacy.failure("control_cleanup", :unknown)
    result
  end

  def acquire_playback(pid, token, deadline),
    do: GenServer.call(pid, {:acquire_playback, token, deadline}, 1_000)

  def verification_retired?(pid, id, owner),
    do: GenServer.call(pid, {:verification_retired, id, owner}, 1_000)

  def reserve_attempt(pid, id, fence, bytes, entries, purpose \\ :capture) do
    reserve_attempt_measured(pid, id, fence, bytes, entries, purpose, 2)
  end

  defp reserve_attempt_measured(pid, id, fence, bytes, entries, purpose, retries) do
    result =
      with {:ok, root, token, epoch} <- GenServer.call(pid, :allocation_context, 1_000),
           {:ok, allocated, count} <- Filesystem.allocation(root),
           do:
             GenServer.call(
               pid,
               {:reserve_resources, id, fence, bytes, entries, token, epoch, allocated, count,
                purpose},
               1_000
             )

    if Ledger.remeasure?(result, retries),
      do: reserve_attempt_measured(pid, id, fence, bytes, entries, purpose, retries - 1),
      else: result
  end

  def attempt_quiescent(pid, fence), do: GenServer.call(pid, {:resources_quiescent, fence}, 5_000)

  def verification_slot(pid, id), do: verification_slot_measured(pid, id, 2)

  defp verification_slot_measured(pid, id, retries) do
    result =
      with {:ok, root, token, epoch} <- GenServer.call(pid, :allocation_context, 1_000),
           {:ok, bytes, entries} <- Filesystem.allocation(root),
           do: GenServer.call(pid, {:verification_slot, id, token, epoch, bytes, entries}, 1_000)

    if Ledger.remeasure?(result, retries),
      do: verification_slot_measured(pid, id, retries - 1),
      else: result
  end

  def verification_done(pid, id), do: GenServer.call(pid, {:verification_done, id}, 1_000)
  def preview_slot(pid), do: GenServer.call(pid, :preview_slot, 1_000)
  def preview_done(pid, token), do: GenServer.call(pid, {:preview_done, token}, 1_000)

  defp expire_latest(s, key, token, row) do
    case :ets.lookup(:mf_live_ecg, key) do
      [{^key, _, expires, _}] ->
        remaining = expires - System.monotonic_time(:millisecond)

        if remaining > 0 do
          timer = Process.send_after(self(), {:latest_expire, key, token}, remaining)
          %{s | latest: Map.put(s.latest, key, %{row | timer: timer})}
        else
          drop_latest(s, elem(key, 0))
        end

      _ ->
        drop_latest(s, elem(key, 0))
    end
  end

  defp connection_gate_alive?(nil, _ref), do: true

  defp connection_gate_alive?(%{owner: owner, ref: ref, poisoned: false} = gate, ref),
    do: not Map.get(gate, :retiring, false) and Process.alive?(owner)

  defp connection_gate_alive?(_, _), do: false

  defp drop_connections(connections, ref) do
    Map.reject(connections, fn
      {_, %{ref: ^ref}} ->
        true

      {_, %{gate_ref: ^ref, ref: socket_ref}} ->
        Process.demonitor(socket_ref, [:flush])
        true

      _ ->
        false
    end)
  end

  def terminate(reason, s) do
    graceful = reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
    # The same proof callers are the actual SDK writers, bounded filesystem
    # workers and raw manifest installers. A poisoned coordinator map alone
    # neither proves nor disproves that those physical owners have finished.
    if graceful and await_physical_shutdown(s, System.monotonic_time(:millisecond) + 30_000) do
      send(s.guardian, {:release_root, self(), s.guardian_token})

      receive do
        {:root_released, token} when token == s.guardian_token -> :ok
      after
        1_000 -> System.halt(1)
      end
    else
      # Do not close the flock while an admitted/unknown effect can still run.
      # The independent holder retains it until the entire VM has stopped.
      System.halt(1)
    end
  end

  defp assert_root_trusted!(s) do
    unless trusted_root?(s), do: System.halt(1)
    :ok
  end

  defp trusted_root?(s) do
    Port.info(s.port) != nil and EffectiveUID.resolve() == {:ok, s.uid} and
      Filesystem.root_identity(s.root) == {:ok, s.root_identity} and
      Filesystem.trusted_path(s.root, s.uid) == :ok and
      Filesystem.secure_file_identity(Path.join(s.root, "capture-service.lock"), s.uid) ==
        {:ok, s.lock_identity} and
      Filesystem.secure_file_identity(Path.join(s.root, "deployment-v4.json"), s.uid) ==
        {:ok, s.marker_identity} and
      Filesystem.identity(s.root, s.uuid, s.uid) == :ok
  end

  defp track_consumer(s, pid) do
    if Map.has_key?(s.consumers, pid),
      do: s,
      else: %{s | consumers: Map.put(s.consumers, pid, Process.monitor(pid))}
  end

  defp consumer_down(s, ref, pid, reason) do
    if s.consumers[pid] == ref do
      %{
        s
        | consumers: Map.delete(s.consumers, pid),
          unsafe_consumer: s.unsafe_consumer or reason != :normal
      }
    else
      s
    end
  end

  defp release_playback(s, owner, token) do
    case s.playbacks[token] do
      %{owner: ^owner, ref: ref} ->
        Process.demonitor(ref, [:flush])
        %{s | playbacks: Map.delete(s.playbacks, token)}

      _ ->
        s
    end
  end

  defp playback_down(s, ref, owner) do
    Enum.reduce(s.playbacks, s, fn
      {token, %{owner: ^owner, ref: ^ref}}, acc -> release_playback(acc, owner, token)
      _, acc -> acc
    end)
  end

  defp await_physical_shutdown(s, deadline) do
    consumers = Map.delete(s.consumers, s.creator)
    active = active_metadata_owners?(s)
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      s.unsafe_consumer ->
        false

      map_size(consumers) == 0 and not active and map_size(s.playbacks) == 0 ->
        true

      remaining <= 0 ->
        false

      true ->
        wait_shutdown_message(s, deadline, remaining)
    end
  end

  defp active_metadata_owners?(s) do
    metadata_owners =
      if(s.maintenance, do: [s.maintenance.owner], else: []) ++
        Enum.map(s.gates, fn {_, v} -> v.owner end) ++
        Enum.map(s.resources, fn {_, v} -> v.owner end) ++
        Enum.map(s.jobs, fn {_, v} -> v.owner end) ++
        Enum.map(s.permits, fn {_, v} -> v.owner end) ++
        Enum.map(s.sessions, fn {_, v} -> v.owner end) ++
        if(s.preview, do: [s.preview.owner], else: [])

    Enum.any?(metadata_owners, &(&1 != s.creator and Process.alive?(&1)))
  end

  defp wait_shutdown_message(s, deadline, remaining) do
    receive do
      {:DOWN, ref, :process, pid, reason} ->
        if ref == s.guardian_ref, do: System.halt(1)
        next = s |> consumer_down(ref, pid, reason) |> playback_down(ref, pid)
        await_physical_shutdown(next, deadline)

      {:release_playback, owner, token} ->
        await_physical_shutdown(release_playback(s, owner, token), deadline)
    after
      min(remaining, 100) -> await_physical_shutdown(s, deadline)
    end
  end

  defp transfer_root_lock(port) do
    root_owner = self()
    token = make_ref()

    guardian =
      spawn(fn ->
        Process.flag(:trap_exit, true)
        root_ref = Process.monitor(root_owner)
        send(root_owner, {:root_guardian_ready, self()})

        receive do
          {:own_root, ^root_owner, ^port} ->
            :erlang.link(port)
            send(root_owner, {:root_guardian_owned, self()})
            guard_root(root_owner, root_ref, port, token)

          {:DOWN, ^root_ref, :process, ^root_owner, _} ->
            System.halt(1)
        after
          1_000 -> System.halt(1)
        end
      end)

    ref = Process.monitor(guardian)

    receive do
      {:root_guardian_ready, ^guardian} -> :ok
    after
      1_000 -> System.halt(1)
    end

    true = Port.connect(port, guardian)
    :erlang.unlink(port)
    send(guardian, {:own_root, root_owner, port})

    receive do
      {:root_guardian_owned, ^guardian} -> {guardian, ref, token}
    after
      1_000 -> System.halt(1)
    end
  end

  defp guard_root(root_owner, root_ref, port, token) do
    receive do
      {:release_root, ^root_owner, ^token} ->
        Process.demonitor(root_ref, [:flush])
        true = Port.command(port, "release\n")
        await_lock_release(port, root_owner, token)

      {:DOWN, ^root_ref, :process, ^root_owner, _} ->
        System.halt(1)

      {^port, {:exit_status, _}} ->
        System.halt(1)

      {:EXIT, ^port, _} ->
        System.halt(1)

      _ ->
        guard_root(root_owner, root_ref, port, token)
    end
  end

  defp await_lock_release(port, root_owner, token) do
    receive do
      {^port, {:exit_status, 0}} -> send(root_owner, {:root_released, token})
      {^port, {:exit_status, _}} -> System.halt(1)
      {:EXIT, ^port, :normal} -> await_lock_release(port, root_owner, token)
      _ -> await_lock_release(port, root_owner, token)
    after
      1_000 -> System.halt(1)
    end
  end

  defp verified_quiescence?(proof, s, prefix, expected) do
    proof[:scope] in [:full_journal, :quiescent_handoff] and proof[:root_owner] == self() and
      proof[:root_token] == s.token and proof[:root] == s.root and
      proof[:receipt] == prefix.receipt and match?({:ok, _}, MedEx.Receipt.parse(prefix.receipt)) and
      String.starts_with?(Path.expand(prefix.artifact_dir), expected) and Port.info(s.port) != nil
  end
end
