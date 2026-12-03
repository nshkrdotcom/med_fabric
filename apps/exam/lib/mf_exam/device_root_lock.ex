defmodule MedFabric.Exam.DeviceRootLock do
  @moduledoc "Exclusive service-owned root, immutable deployment identity and local effect gates. Lock loss is fail-stop."
  use GenServer, shutdown: 35_000
  import Bitwise
  alias MedEx.Storage.{EffectiveUID, RootAuthority}
  alias MedFabric.Exam.LogPrivacy
  alias MedFabric.Store.AcquisitionSessions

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
  # Called only by a current gate owner after SDK recover acquired its attempt
  # lock and returned :enoent. Files remain physically retained and quota charged.
  def unpublished_quiescent(pid, key, fence),
    do: GenServer.call(pid, {:unpublished_quiescent, key, fence}, 5_000)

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

    with {:ok, budgets} <- quotas(opts),
         {:ok, uid} <- EffectiveUID.resolve(),
         existed = File.exists?(root),
         :ok <- File.mkdir_p(root),
         :ok <- if(existed, do: :ok, else: File.chmod(root, 0o700)),
         :ok <- trusted_path(root, uid),
         {:ok, root_identity} <- root_identity(root),
         :ok <- identity(root, uuid, uid),
         {:ok, marker_identity} <-
           secure_file_identity(Path.join(root, "deployment-v3.json"), uid),
         {:ok, lock_identity} <- ensure_lock_file(root, uid),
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
               root_identity(root) == {:ok, root_identity} and trusted_path(root, uid) == :ok and
               secure_file_identity(path, uid) == {:ok, lock_identity} and
               secure_file_identity(Path.join(root, "deployment-v3.json"), uid) ==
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

    if AcquisitionSessions.identifier?(id) and is_pid(owner) and
         (Map.has_key?(s.sessions, id) or (map_size(s.sessions) == 0 and map_size(s.jobs) < 2)) do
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
    if Enum.any?(s.resources, fn {_, r} -> r.id == id and r.active end) do
      {:reply, {:error, :prior_effect_not_quiescent}, s}
    else
      if prior = s.sessions[id], do: Process.demonitor(prior.ref, [:flush])
      {:reply, :ok, drop_latest(%{s | sessions: Map.delete(s.sessions, id)}, id)}
    end
  end

  def handle_call(:allocation_context, _, s) do
    assert_root_trusted!(s)
    {:reply, {:ok, s.root, s.token, s.allocation_epoch}, s}
  end

  def handle_call({:control_permit, ids, class}, {owner, _}, s) do
    assert_root_trusted!(s)

    if valid_control_request?(ids, class) and control_capacity?(s, class, ids) and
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
    case s.permits[token] do
      %{owner: ^owner, ref: ref, poisoned: false} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{s | permits: Map.delete(s.permits, token)}}

      _ ->
        {:reply, {:error, :checkout_cleanup_unknown}, s}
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

    eligible =
      token == s.token and epoch == s.allocation_epoch and
        map_size(s.jobs) < verification_limit(s) and not Map.has_key?(s.jobs, id)

    fits = verification_fits?(s, disk_bytes, disk_entries, map_size(s.playbacks))

    cond do
      eligible and fits ->
        next = track_consumer(s, owner)
        {:reply, :ok, put_in(next.jobs[id], %{owner: owner, ref: Process.monitor(owner)})}

      eligible and verification_fits?(s, disk_bytes, disk_entries, 0) ->
        {:reply, {:error, :verification_busy}, s}

      true ->
        {:reply, {:error, verification_refusal(s.jobs[id], fits)}, s}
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

    if is_reference(token) and is_integer(deadline) and
         System.monotonic_time(:millisecond) < deadline and
         map_size(s.playbacks) < 2 and
         Enum.all?(s.playbacks, fn {_, v} -> v.owner != owner end) and
         memory_fits?(s, :playback, map_size(s.playbacks)) do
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

  def handle_call({:bind_connection, key, connection, socket}, {pid, _}, s) do
    case s.gates[key] do
      %{owner: ^pid, ref: gate_ref, poisoned: false} ->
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

    case s.gates[key] do
      nil ->
        if connection = s.connections[key], do: Process.demonitor(connection.ref, [:flush])
        s = %{s | connections: Map.delete(s.connections, key)}
        ref = Process.monitor(pid)
        {:reply, :ok, put_in(s.gates[key], %{owner: pid, ref: ref, poisoned: false})}

      %{owner: ^pid, poisoned: false} ->
        {:reply, :ok, s}

      %{poisoned: true} ->
        {:reply, {:error, :prior_effect_quiescence_required}, s}

      _ ->
        {:reply, {:error, :effect_in_flight}, s}
    end
  end

  def handle_call({:recover_gate, key}, {pid, _}, s) do
    case s.gates[key] do
      %{owner: owner, ref: ref, poisoned: true} ->
        if owner == pid or not Process.alive?(owner) do
          Process.demonitor(ref, [:flush])

          {:reply, :ok,
           put_in(s.gates[key], %{owner: pid, ref: Process.monitor(pid), poisoned: true})}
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
      Path.join([s.root, "acquisitions-v3", MedEx.Serialization.sha256(id), name]) <>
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
        s = put_in(s.gates[key], %{gate | poisoned: true})
        {:reply, :ok, %{s | connections: drop_connections(s.connections, ref)}}

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  def handle_call({:release, key}, {pid, _}, s) do
    case s.gates[key] do
      %{owner: ^pid, ref: ref, poisoned: false} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{s | gates: Map.delete(s.gates, key)}}

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  defp reply_reserve_resources(
         %{token: token, allocation_epoch: epoch} = s,
         _owner,
         %{token: token, epoch: measured_epoch}
       )
       when measured_epoch != epoch,
       do: {:reply, {:error, :resource_measurement_changed}, s}

  defp reply_reserve_resources(s, owner, r) do
    eligible = reserve_eligible?(s, owner, r)
    disk_fits = reserve_disk_fits?(s, r)
    memory_fits = memory_fits?(s, :capture, map_size(s.playbacks))

    cond do
      eligible and disk_fits and memory_fits ->
        value = %{
          id: r.id,
          owner: owner,
          ref: Process.monitor(owner),
          bytes: r.bytes,
          entries: r.entries,
          active: true
        }

        {:reply, :ok, put_in(s.resources[r.fence], value)}

      eligible and disk_fits and r.purpose != :capture and memory_fits?(s, :capture, 0) ->
        {:reply, {:error, :verification_busy}, s}

      true ->
        {:reply, {:error, :root_resource_capacity}, s}
    end
  end

  defp reserve_eligible?(s, owner, r) do
    reserve_request_valid?(s, r) and reserve_capacity_open?(s, r) and
      settlement_owner?(s, owner, r.id, r.purpose)
  end

  defp reserve_request_valid?(s, r) do
    r.token == s.token and r.epoch == s.allocation_epoch and
      AcquisitionSessions.identifier?(r.id) and AcquisitionSessions.identifier?(r.fence) and
      is_integer(r.bytes) and r.bytes > 0 and is_integer(r.entries) and r.entries > 0
  end

  defp reserve_capacity_open?(s, r) do
    active = Enum.filter(s.resources, fn {_, res} -> res.active end)

    length(active) < 2 and Enum.all?(active, fn {_, res} -> res.id == r.id end) and
      not Map.has_key?(s.resources, r.fence)
  end

  defp reserve_disk_fits?(s, r) do
    {retained_bytes, retained_entries} =
      Enum.reduce(s.resources, {0, 0}, fn {_, res}, {b, e} ->
        {b + res.bytes, e + res.entries}
      end)

    r.disk_bytes + retained_bytes + r.bytes + map_size(s.jobs) * 201_326_592 <= s.quotas.bytes and
      r.disk_entries + retained_entries + r.entries + map_size(s.jobs) * 8 <= s.quotas.entries
  end

  defp settlement_owner?(_, _, _, :capture), do: true

  defp settlement_owner?(s, owner, id, {:settlement, name}) do
    match?(%{owner: ^owner}, s.jobs[id]) and
      match?(%{owner: ^owner, poisoned: false}, s.gates[{id, name}])
  end

  defp settlement_owner?(_, _, _, _), do: false

  defp valid_control_request?(ids, class) do
    class in [:ordinary, :urgent] and is_list(ids) and length(ids) <= 64 and
      Enum.all?(ids, &AcquisitionSessions.identifier?/1)
  end

  defp control_capacity?(state, class, ids) do
    ordinary = Enum.count(state.permits, fn {_, permit} -> permit.class == :ordinary end)
    requested = MapSet.new(ids)

    map_size(state.permits) < 3 and (class == :urgent or ordinary < 2) and
      Enum.all?(state.permits, fn {_, permit} ->
        permit.class != class or MapSet.disjoint?(permit.ids, requested)
      end)
  end

  defp verification_limit(s) do
    capturing =
      map_size(s.sessions) > 0 or Enum.any?(s.resources, fn {_, resource} -> resource.active end)

    if capturing, do: 1, else: s.quotas.workers
  end

  defp verification_fits?(s, disk_bytes, disk_entries, playbacks) do
    reserved_bytes = Enum.reduce(s.resources, 0, fn {_, r}, n -> n + r.bytes end)
    reserved_entries = Enum.reduce(s.resources, 0, fn {_, r}, n -> n + r.entries end)

    disk_bytes + reserved_bytes + (map_size(s.jobs) + 1) * 201_326_592 <= s.quotas.bytes and
      disk_entries + reserved_entries + (map_size(s.jobs) + 1) * 8 <= s.quotas.entries and
      memory_fits?(s, :verification, playbacks)
  end

  defp memory_fits?(s, kind, playbacks) do
    active = Enum.count(s.resources, fn {_, r} -> r.active end)
    charged = if kind == :capture, do: active, else: map_size(s.resources)
    capturing = map_size(s.sessions) > 0 or active > 0
    headroom = if kind == :playback and capturing and map_size(s.jobs) == 0, do: 1, else: 0

    (charged + map_size(s.jobs) + playbacks + 1 + headroom) * 536_870_912 <=
      s.quotas.memory_bytes
  end

  defp verification_refusal(job, fits) do
    cond do
      job && not Process.alive?(job.owner) -> :verification_cleanup_unknown
      not fits -> :verification_resource_capacity
      true -> :verification_busy
    end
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

    {:noreply,
     %{
       s
       | connections: drop_connections(s.connections, ref),
         permits:
           Map.new(s.permits, fn {k, p} ->
             {k, if(p.ref == ref, do: %{p | poisoned: true}, else: p)}
           end),
         gates:
           Map.new(s.gates, fn {k, v} ->
             {k, if(v.ref == ref, do: %{v | poisoned: true}, else: v)}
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
    with {:ok, root, token, epoch} <- GenServer.call(pid, :allocation_context, 1_000),
         {:ok, allocated, count} <- allocation(root),
         do:
           GenServer.call(
             pid,
             {:reserve_resources, id, fence, bytes, entries, token, epoch, allocated, count,
              purpose},
             1_000
           )
  end

  def attempt_quiescent(pid, fence), do: GenServer.call(pid, {:resources_quiescent, fence}, 5_000)

  def verification_slot(pid, id) do
    with {:ok, root, token, epoch} <- GenServer.call(pid, :allocation_context, 1_000),
         {:ok, bytes, entries} <- allocation(root),
         do: GenServer.call(pid, {:verification_slot, id, token, epoch, bytes, entries}, 1_000)
  end

  def verification_done(pid, id), do: GenServer.call(pid, {:verification_done, id}, 1_000)
  def preview_slot(pid), do: GenServer.call(pid, :preview_slot, 1_000)
  def preview_done(pid, token), do: GenServer.call(pid, {:preview_done, token}, 1_000)

  defp quotas(opts) do
    quotas = %{
      bytes: Keyword.get(opts, :disk_bytes, 17_179_869_184),
      entries: Keyword.get(opts, :disk_entries, 4_000_000),
      workers: Keyword.get(opts, :verification_workers, 2),
      memory_bytes: Keyword.get(opts, :memory_bytes, 2_147_483_648)
    }

    if is_integer(quotas.bytes) and quotas.bytes > 0 and is_integer(quotas.entries) and
         quotas.entries > 0 and quotas.workers in 1..8 and is_integer(quotas.memory_bytes) and
         quotas.memory_bytes >= 536_870_912,
       do: {:ok, quotas},
       else: {:error, :invalid_root_admission_budgets}
  end

  # GNU du reports allocated blocks, including retained physical prefix copies and orphans.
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

  # Traversal also charges every directory entry; evidence is never deleted for quota.
  defp allocation(root) do
    with {output, 0} <-
           System.cmd("du", ["--summarize", "--block-size=1", "--", root], stderr_to_stdout: true),
         {bytes, _} <- Integer.parse(output),
         {:ok, entries} <- entry_count(root, 4_000_000) do
      {:ok, bytes, entries}
    else
      _ -> {:error, :root_allocation_unknown}
    end
  end

  defp entry_count(path, remaining) when remaining > 0 do
    case File.lstat(path) do
      {:ok, %{type: :directory}} ->
        count_directory(path, remaining)

      {:ok, %{type: :regular}} ->
        {:ok, 1}

      _ ->
        {:error, :untrusted_artifact_inventory}
    end
  end

  defp entry_count(_, _), do: {:error, :root_entry_capacity}

  defp count_directory(path, remaining) do
    with {:ok, names} <- File.ls(path) do
      Enum.reduce_while(names, {:ok, 1}, fn name, {:ok, total} ->
        count_child(Path.join(path, name), remaining, total)
      end)
    end
  end

  defp count_child(path, remaining, total) do
    case entry_count(path, remaining - total) do
      {:ok, n} -> {:cont, {:ok, total + n}}
      error -> {:halt, error}
    end
  end

  defp connection_gate_alive?(nil, _ref), do: true

  defp connection_gate_alive?(%{owner: owner, ref: ref, poisoned: false}, ref),
    do: Process.alive?(owner)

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
      root_identity(s.root) == {:ok, s.root_identity} and trusted_path(s.root, s.uid) == :ok and
      secure_file_identity(Path.join(s.root, "capture-service.lock"), s.uid) ==
        {:ok, s.lock_identity} and
      secure_file_identity(Path.join(s.root, "deployment-v3.json"), s.uid) ==
        {:ok, s.marker_identity} and
      identity(s.root, s.uuid, s.uid) == :ok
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

  defp ensure_lock_file(root, uid) do
    path = Path.join(root, "capture-service.lock")

    result =
      case File.lstat(path) do
        {:error, :enoent} ->
          File.open(path, [:write, :binary, :exclusive], fn io ->
            :ok = File.chmod(path, 0o600)
            :file.sync(io)
          end)
          |> synced(root)

        {:ok, _} ->
          :ok

        _ ->
          {:error, :untrusted_lock_file}
      end

    with :ok <- result, do: secure_file_identity(path, uid)
  end

  defp secure_file_identity(path, uid) do
    case File.lstat(path) do
      {:ok, %{type: :regular, uid: ^uid, mode: mode, major_device: device, inode: inode}}
      when (mode &&& 0o022) == 0 ->
        {:ok, {device, inode}}

      _ ->
        {:error, :untrusted_root_file}
    end
  end

  def trusted_path(path) do
    case EffectiveUID.resolve() do
      {:ok, uid} -> trusted_path(path, uid)
      _ -> {:error, :untrusted_artifact_root}
    end
  end

  defp trusted_path(path, uid) do
    components = Path.split(Path.expand(path))
    paths = Enum.scan(components, &Path.join(&2, &1))

    if Enum.all?(paths, &trusted_component?(&1, Path.expand(path), uid)),
      do: :ok,
      else: {:error, :untrusted_artifact_root}
  end

  defp root_identity(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory, major_device: device, inode: inode}} -> {:ok, {device, inode}}
      _ -> {:error, :untrusted_artifact_root}
    end
  end

  defp trusted_component?(p, path, uid) do
    role = if p == path, do: :private, else: :ancestor

    case File.lstat(p) do
      {:ok, stat} -> RootAuthority.trusted_directory_stat?(stat, uid, role)
      _ -> false
    end
  end

  defp identity(root, uuid, uid) do
    path = Path.join(root, "deployment-v3.json")
    bytes = MedEx.CanonicalJSON.encode(%{"revision" => "3", "deployment_uuid" => uuid})

    case File.lstat(path) do
      {:error, :enoent} ->
        initialize_identity(root, path, bytes)

      {:ok, _} ->
        with {:ok, _} <- secure_file_identity(path, uid),
             {:ok, ^bytes} <- File.read(path),
             do: :ok,
             else: (_ -> {:error, :artifact_identity_mismatch})

      _ ->
        {:error, :artifact_identity_mismatch}
    end
  end

  defp synced({:ok, :ok}, root), do: MedEx.Storage.File.sync_directory(root)
  defp synced(error, _), do: error

  defp verified_quiescence?(proof, s, prefix, expected) do
    proof[:scope] == :full_journal and proof[:root_owner] == self() and
      proof[:root_token] == s.token and proof[:root] == s.root and
      proof[:receipt] == prefix.receipt and match?({:ok, _}, MedEx.Receipt.parse(prefix.receipt)) and
      String.starts_with?(Path.expand(prefix.artifact_dir), expected) and Port.info(s.port) != nil
  end

  defp initialize_identity(root, path, bytes) do
    case File.ls(root) do
      {:ok, []} ->
        File.open(path, [:write, :binary, :exclusive], fn io ->
          :ok = File.chmod(path, 0o600)
          write_identity(io, bytes)
        end)
        |> synced(root)

      _ ->
        {:error, :unmarked_artifact_namespace}
    end
  end

  defp write_identity(io, bytes) do
    :ok = IO.binwrite(io, bytes)
    :file.sync(io)
  end
end
