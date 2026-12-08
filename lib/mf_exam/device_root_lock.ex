defmodule MedFabric.Exam.DeviceRootLock do
  @moduledoc "Exclusive service-owned root, immutable deployment identity and local effect gates. Lock loss is fail-stop."
  use GenServer, shutdown: 35_000
  alias MedEx.Storage.{EffectiveUID, RootLock}
  alias MedFabric.Exam.{ChunkReclamation, LogPrivacy}
  alias MedFabric.Exam.DeviceRootLock.{Filesystem, Gate, Ledger}
  alias MedFabric.Store.AcquisitionSessions

  @doc "Verify that a capture path and its ancestors satisfy local trust rules."
  defdelegate trusted_path(path), to: Filesystem

  def start_link(opts) do
    case GenServer.start_link(__MODULE__, {self(), opts}, name: Keyword.fetch!(opts, :name)) do
      {:error, {:shutdown, reason}} -> {:error, reason}
      result -> result
    end
  end

  def gate(pid, key, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    request = {:gate, key, deadline}

    try do
      GenServer.call(pid, request, 5_000)
    catch
      :exit, {:timeout, _} -> GenServer.call(pid, request, 5_000)
    end
  end

  def release(pid, key), do: GenServer.call(pid, {:release, key}, 5_000)

  def recover_gate(pid, key, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    request = {:recover_gate, key, deadline}

    try do
      GenServer.call(pid, request, 5_000)
    catch
      :exit, {:timeout, _} -> GenServer.call(pid, request, 5_000)
    end
  end

  def settle_gate(pid, key, prefix), do: GenServer.call(pid, {:settle_gate, key, prefix}, 5_000)
  # Called by the current gate owner after SDK recovery proves no identity
  # under its attempt lock. Files remain retained until quiescent maintenance.
  def unpublished_quiescent(pid, key, fence),
    do: GenServer.call(pid, {:unpublished_quiescent, key, fence}, 5_000)

  # The one-argument readiness call is for explicit non-serving/offline owners.
  def reconciled(pid), do: GenServer.call(pid, :reconciled, 5_000)
  def reconciled(pid, epoch), do: GenServer.call(pid, {:reconciled, epoch}, 5_000)
  def reset_for_recovery(pid), do: GenServer.call(pid, :reset_for_recovery, 5_000)

  def bind_runtime(pid, epoch, runtime),
    do: GenServer.call(pid, {:bind_runtime, epoch, runtime}, 5_000)

  @dependencies [
    MedFabric.Exam.Database,
    MedFabric.Exam.UrgentDatabase,
    MedFabric.Exam.EffectDatabase,
    MedFabric.Exam.AcquisitionRegistry,
    MedFabric.Exam.Writers
  ]

  @doc "Bounded quiescent maintenance; unknown cleanup retains the exclusive claim."
  def maintain(context) do
    owner = context.root_owner

    with {:ok, token} <- GenServer.call(owner, :begin_maintenance, 5_000) do
      finish_maintenance(owner, token, ChunkReclamation.run(context, token))
    end
  rescue
    error ->
      LogPrivacy.failure("chunk_reclamation", error, __STACKTRACE__)
      System.halt(1)
  catch
    :exit, _ -> System.halt(1)
  end

  defp finish_maintenance(owner, token, {:complete, _}),
    do: GenServer.call(owner, {:maintenance_done, token}, 5_000)

  defp finish_maintenance(owner, token, {:blocked_integrity, reason}) do
    with :ok <- GenServer.call(owner, {:maintenance_done, token}, 5_000),
         do: {:error, {:blocked_integrity, reason}}
  end

  defp finish_maintenance(owner, token, {:pre_effect_refusal, reason}) do
    with :ok <- GenServer.call(owner, {:maintenance_done, token}, 5_000),
         do: {:error, {:maintenance_refused, reason}}
  end

  defp finish_maintenance(_, _, _), do: System.halt(1)

  def maintenance_current?(pid, token),
    do: GenServer.call(pid, {:maintenance_current, token}, 5_000)

  def maintenance_effect(pid, token),
    do: GenServer.call(pid, {:maintenance_effect, token}, 5_000)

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
        {:ok,
         Map.merge(state, %{
           creator: caller,
           runtime_required: Keyword.get(opts, :runtime_required, false),
           runtime: nil,
           dependencies: %{},
           recovery_owner: nil
         })}
    end
  end

  defp initialize(opts) do
    root = Path.expand(Keyword.fetch!(opts, :root))
    uuid = Keyword.fetch!(opts, :deployment_uuid)
    existing_only = Keyword.get(opts, :existing_only, false)

    with {:ok, budgets} <- Ledger.quotas(opts),
         {:ok, uid} <- EffectiveUID.resolve(),
         :ok <- prepare_root(root, uuid, uid, existing_only),
         :ok <- Filesystem.trusted_path(root, uid),
         {:ok, root_identity} <- Filesystem.root_identity(root),
         {:ok, lock_identity} <- prepare_lock_file(root, uid, existing_only),
         path = Path.join(root, "capture-service.lock"),
         {:ok, guardian, guardian_ref, port, guardian_token} <-
           RootLock.prepare(path) do
      initialize_owned_root(
        root,
        uuid,
        uid,
        root_identity,
        lock_identity,
        budgets,
        existing_only,
        {guardian, guardian_ref, port, guardian_token}
      )
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp prepare_root(root, uuid, uid, true) do
    with :ok <- Filesystem.trusted_path(root, uid),
         do: Filesystem.verify_identity(root, uuid, uid)
  end

  defp prepare_root(root, _uuid, _uid, false) do
    existed = File.exists?(root)

    with :ok <- File.mkdir_p(root),
         do: if(existed, do: :ok, else: File.chmod(root, 0o700))
  end

  defp prepare_lock_file(root, uid, true),
    do: Filesystem.secure_file_identity(Path.join(root, "capture-service.lock"), uid)

  defp prepare_lock_file(root, uid, false), do: Filesystem.ensure_lock_file(root, uid)

  defp initialize_owned_root(
         root,
         uuid,
         uid,
         root_identity,
         lock_identity,
         budgets,
         existing_only,
         {guardian, guardian_ref, port, guardian_token}
       ) do
    path = Path.join(root, "capture-service.lock")

    with true <- EffectiveUID.resolve() == {:ok, uid},
         true <- Filesystem.root_identity(root) == {:ok, root_identity},
         :ok <- Filesystem.trusted_path(root, uid),
         {:ok, ^lock_identity} <- Filesystem.secure_file_identity(path, uid) do
      :ok = RootLock.activate(guardian, guardian_ref, guardian_token)

      marker_identity =
        initialize_marker(root, uuid, uid, guardian, guardian_ref, guardian_token, existing_only)

      {:ok,
       %{
         guardian: guardian,
         guardian_ref: guardian_ref,
         guardian_token: guardian_token,
         consumers: %{},
         scopes: %{},
         scope_receipts: %{},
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
         sessions: %{},
         latest: %{},
         allocation_epoch: 0,
         resources: %{},
         jobs: %{},
         playbacks: %{},
         quotas: budgets
       }}
    else
      error ->
        RootLock.cancel(guardian, guardian_ref, guardian_token)

        case error do
          {:error, reason} -> {:stop, reason}
          _ -> {:stop, :untrusted_artifact_root}
        end
    end
  catch
    {:marker_initialization_failed, reason} -> {:stop, reason}
  end

  defp initialize_marker(root, uuid, uid, guardian, ref, token, existing_only) do
    identity = if existing_only, do: &Filesystem.verify_identity/3, else: &Filesystem.identity/3

    with :ok <- identity.(root, uuid, uid),
         {:ok, identity} <-
           Filesystem.secure_file_identity(Path.join(root, "deployment-v4.json"), uid) do
      identity
    else
      {:error, {:unknown, _}} ->
        System.halt(1)

      {:error, reason} ->
        :ok = RootLock.release(guardian, ref, token)
        throw({:marker_initialization_failed, reason})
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

  def handle_call({:admit_source, id, owner}, {caller, _}, s) do
    assert_root_trusted!(s)
    prior = s.sessions[id]

    if caller == owner and runtime_admission?(s, caller) and Ledger.source_eligible?(s, id, owner) and
         replaceable_source?(prior, owner) do
      retained = retain_confirmed_source(prior)
      next = %{owner: owner, ref: Process.monitor(owner), confirmed: false, retained: retained}
      {:reply, :ok, put_in(s.sessions[id], next)}
    else
      {:reply, {:error, :root_source_capacity}, s}
    end
  end

  def handle_call({:confirm_source, id, binding}, {owner, _}, s) do
    case s.sessions[id] do
      %{owner: ^owner, confirmed: false} = prior ->
        if runtime_admission?(s, owner) and binding.id == id and
             is_integer(binding.generation) and binding.generation > 0 do
          demonitor_owner(prior.retained)
          next = %{prior | confirmed: true, retained: nil} |> Map.put(:binding, binding)
          {:reply, :ok, put_in(s.sessions[id], next)}
        else
          {:reply, {:error, :source_reservation_missing}, s}
        end

      _ ->
        {:reply, {:error, :source_reservation_missing}, s}
    end
  end

  def handle_call({:abandon_source, id}, {owner, _}, s) do
    case s.sessions[id] do
      %{owner: ^owner, confirmed: false, ref: ref, retained: retained} ->
        Process.demonitor(ref, [:flush])

        sessions =
          if retained, do: Map.put(s.sessions, id, retained), else: Map.delete(s.sessions, id)

        {:reply, :ok, %{s | sessions: sessions}}

      _ ->
        {:reply, :ok, s}
    end
  end

  def handle_call({:source_quiescent, id}, {caller, _}, s) do
    assert_root_trusted!(s)

    cond do
      not runtime_admission?(s, caller) ->
        {:reply, {:error, :runtime_fenced}, s}

      Ledger.source_quiescent?(s, id) and not acquisition_scope_live?(s, id) and
        not Enum.any?(s.openings, fn {{other, _}, _} -> other == id end) and
          not Enum.any?(s.gates, fn {{other, _}, _} -> other == id end) ->
        demonitor_owner(s.sessions[id])
        if s.sessions[id], do: demonitor_owner(s.sessions[id].retained)
        {:reply, :ok, drop_latest(%{s | sessions: Map.delete(s.sessions, id)}, id)}

      true ->
        {:reply, {:error, :prior_effect_not_quiescent}, s}
    end
  end

  def handle_call(:allocation_context, {owner, _}, s) do
    assert_root_trusted!(s)

    if runtime_admission?(s, owner),
      do: {:reply, {:ok, s.root, s.token, s.allocation_epoch}, s},
      else: {:reply, {:error, :runtime_fenced}, s}
  end

  def handle_call(
        {:reserve_resources, id, fence, bytes, entries, token, epoch, disk_bytes, disk_entries,
         purpose, deadline},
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

    cond do
      System.monotonic_time(:millisecond) >= deadline -> {:reply, {:error, :admission_expired}, s}
      runtime_admission?(s, owner) -> reply_reserve_resources(s, owner, request)
      true -> {:reply, {:error, :runtime_fenced}, s}
    end
  end

  def handle_call({:resources_quiescent, fence, outcome}, {owner, _}, s)
      when outcome in [:completed, :retired_unknown] do
    case s.resources[fence] do
      %{owner: ^owner, ref: ref, active: true} = resource ->
        Process.demonitor(ref, [:flush])

        # A checked retirement does not discharge an unreconciled disk charge.
        resources =
          if outcome == :retired_unknown,
            do: Map.put(s.resources, fence, %{resource | active: false}),
            else: Map.delete(s.resources, fence)

        {:reply, :ok, %{s | resources: resources, allocation_epoch: s.allocation_epoch + 1}}

      nil when outcome == :completed ->
        {:reply, :ok, s}

      _ ->
        {:reply, {:error, :resource_owner_required}, s}
    end
  end

  def handle_call(
        {:verification_slot, id, token, epoch, disk_bytes, disk_entries, deadline},
        {owner, _},
        s
      ) do
    assert_root_trusted!(s)

    prior = s.jobs[id]
    alive = not is_nil(prior) and Process.alive?(prior.owner)

    result =
      cond do
        System.monotonic_time(:millisecond) >= deadline ->
          {:error, :admission_expired}

        runtime_admission?(s, owner) ->
          Ledger.verification(s, id, token, epoch, disk_bytes, disk_entries, alive)

        true ->
          {:error, :runtime_fenced}
      end

    case result do
      :ok ->
        next = track_consumer(s, owner)
        {:reply, :ok, put_in(next.jobs[id], %{owner: owner, ref: Process.monitor(owner)})}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call({:verification_retired, id, owner}, _, s) do
    assert_root_trusted!(s)

    retired =
      not s.unsafe_consumer and is_nil(s.jobs[id]) and not Map.has_key?(s.consumers, owner) and
        not verification_obligations?(s, owner) and not Process.alive?(owner)

    {:reply, retired, s}
  end

  def handle_call({:rearm_eligible, id}, {caller, _}, s) do
    assert_root_trusted!(s)

    cond do
      not runtime_admission?(s, caller) -> {:reply, {:error, :runtime_fenced}, s}
      s.unsafe_consumer -> {:reply, {:error, :untrusted_root}, s}
      s.maintenance != nil -> {:reply, {:error, :root_maintenance}, s}
      not rearm_quiescent?(s, id) -> {:reply, {:error, :prior_effect_not_quiescent}, s}
      true -> {:reply, {:ok, s.uuid, %{root: s.root, token: s.token}}, s}
    end
  end

  def handle_call({:acquire_playback, token, deadline}, {owner, _}, s) do
    assert_root_trusted!(s)

    if runtime_admission?(s, owner) and is_nil(s.maintenance) and is_reference(token) and
         is_integer(deadline) and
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
        retire_verification_slot(s, id, owner, ref)

      _ ->
        {:reply, {:error, :verification_owner_required}, s}
    end
  end

  def handle_call(:deployment_identity, _, s) do
    assert_root_trusted!(s)
    {:reply, {:ok, s.uuid}, s}
  end

  def handle_call({:med_ex_root_ownership, path}, _, s) do
    inside =
      is_binary(path) and Path.expand(path) == path and
        (path == s.root or String.starts_with?(path, s.root <> "/"))

    cond do
      not trusted_root?(s) ->
        System.halt(1)

      not inside ->
        {:reply, {:error, :root_ownership_lost}, s}

      true ->
        {:reply, {:ok, %{root: s.root, token: s.token}}, s}
    end
  end

  def handle_call(
        {:med_ex_begin_consumer, path, {epoch, token} = scope, mode, parent},
        {pid, _},
        s
      )
      when is_reference(token) do
    assert_root_trusted!(s)

    # Recovery's bounded SDK workers run before runtime bind. Their parent is
    # the structural recovery owner, whose exact epoch is held by the root.
    physical_admission =
      runtime_admission?(s, pid) or
        (parent == s.recovery_owner and recovery_active?(s) and monitored_child?(parent, pid))

    if physical_admission and scope_allowed?(s, path, epoch, mode, pid) and
         not Map.has_key?(s.scopes, scope) do
      entry = %{owner: pid, parent: parent, ref: Process.monitor(pid), mode: mode, path: path}
      {:reply, :ok, put_in(s.scopes[scope], entry)}
    else
      {:reply, {:error, :root_scope_unavailable}, s}
    end
  end

  def handle_call({:med_ex_finish_consumer, scope, outcome}, {pid, _}, s)
      when outcome in [:not_started, :completed, :retired_unknown] do
    case s.scopes[scope] do
      %{owner: ^pid, ref: ref} ->
        Process.demonitor(ref, [:flush])
        s = forget_scope_receipt(s, pid)
        receipt = %{scope: scope, outcome: outcome, ref: Process.monitor(pid)}

        {:reply, :ok,
         %{
           s
           | scopes: Map.delete(s.scopes, scope),
             scope_receipts: Map.put(s.scope_receipts, pid, receipt)
         }}

      _ ->
        {:reply, {:error, :root_scope_owner_required}, s}
    end
  end

  def handle_call({:med_ex_consumer_status, {epoch, token} = scope}, {pid, _}, s)
      when is_reference(token) do
    assert_root_trusted!(s)

    status =
      cond do
        epoch != s.token ->
          {:error, :root_epoch_changed}

        match?(%{owner: ^pid}, s.scopes[scope]) ->
          :active

        Map.has_key?(s.scopes, scope) ->
          {:error, :root_scope_owner_required}

        match?(%{scope: ^scope}, s.scope_receipts[pid]) ->
          {:retired, s.scope_receipts[pid].outcome}

        true ->
          :absent
      end

    {:reply, status, s}
  end

  def handle_call(:reset_for_recovery, {owner, _}, %{creator: owner, runtime_required: true} = s) do
    assert_root_trusted!(s)

    unless recovery_quiescent?(s), do: System.halt(1)

    deps = Map.new(@dependencies, &{&1, Process.whereis(&1)})

    unless Enum.all?(deps, fn {_, pid} -> is_pid(pid) and Process.alive?(pid) end),
      do: System.halt(1)

    Enum.each(s.dependencies, fn {_, dep} -> Process.demonitor(dep.ref, [:flush]) end)
    if s.runtime, do: Process.demonitor(s.runtime.ref, [:flush])

    for map <- [s.gates, s.openings, s.connections, s.resources, s.sessions, s.jobs],
        {_, value} <- map,
        do: demonitor_owner(value)

    s = Enum.reduce(Map.keys(s.latest), s, fn {id, _, _}, acc -> drop_latest(acc, id) end)
    s = Enum.reduce(Map.keys(s.scope_receipts), s, &forget_scope_receipt(&2, &1))
    epoch = make_ref()

    monitored =
      Map.new(deps, fn {name, pid} -> {name, %{pid: pid, ref: Process.monitor(pid)}} end)

    {:reply, {:ok, epoch},
     %{
       s
       | token: epoch,
         dependencies: monitored,
         recovery_owner: owner,
         runtime: nil,
         reconciled: false,
         gates: %{},
         openings: %{},
         connections: %{},
         resources: %{},
         sessions: %{},
         jobs: %{},
         handoffs: %{},
         allocation_epoch: s.allocation_epoch + 1
     }}
  end

  def handle_call(:reset_for_recovery, _, s), do: {:reply, {:error, :recovery_owner_required}, s}

  def handle_call({:reconciled, epoch}, {owner, _}, s) do
    assert_root_trusted!(s)

    if owner == s.recovery_owner and epoch == s.token and dependencies_live?(s) and
         map_size(s.scopes) == 0 and map_size(s.consumers) == 0 and
         map_size(s.gates) == 0 and map_size(s.resources) == 0 do
      {:reply, :ok, %{s | reconciled: true, recovery_owner: nil}}
    else
      {:reply, {:error, :recovery_not_complete}, s}
    end
  end

  def handle_call(:reconciled, _, %{runtime_required: false} = s) do
    assert_root_trusted!(s)
    {:reply, :ok, %{s | reconciled: true}}
  end

  def handle_call(:reconciled, _, s), do: {:reply, {:error, :recovery_epoch_required}, s}

  def handle_call({:bind_runtime, epoch, pid}, {pid, _}, s) do
    assert_root_trusted!(s)
    if s.runtime != nil, do: System.halt(1)

    if s.runtime_required and s.reconciled and s.token == epoch and dependencies_live?(s) do
      {:reply, :ok, %{s | runtime: %{pid: pid, ref: Process.monitor(pid)}}}
    else
      {:reply, {:error, :runtime_fenced}, s}
    end
  end

  def handle_call({:bind_runtime, _, _}, _, s), do: {:reply, {:error, :runtime_owner_required}, s}

  def handle_call(:begin_maintenance, {owner, _}, s) do
    assert_root_trusted!(s)
    now = System.monotonic_time(:millisecond)

    if runtime_admission?(s, owner) and Ledger.maintenance_eligible?(s, now) do
      token = make_ref()
      claim = %{owner: owner, token: token, ref: Process.monitor(owner), phase: :planning}
      {:reply, {:ok, token}, %{s | maintenance: claim, last_maintenance: now}}
    else
      {:reply, {:error, :maintenance_busy}, s}
    end
  end

  def handle_call({:maintenance_current, token}, {owner, _}, s) do
    assert_root_trusted!(s)
    {:reply, match?(%{owner: ^owner, token: ^token}, s.maintenance), s}
  end

  def handle_call({:maintenance_effect, token}, {owner, _}, s) do
    assert_root_trusted!(s)

    case s.maintenance do
      %{owner: ^owner, token: ^token} when map_size(s.scopes) == 0 ->
        {:reply, :ok, put_in(s.maintenance.phase, :mutating)}

      _ ->
        {:reply, {:error, :maintenance_owner_required}, s}
    end
  end

  def handle_call({:maintenance_done, token}, {owner, _}, s) do
    case s.maintenance do
      %{owner: ^owner, token: ^token, ref: ref} when map_size(s.scopes) == 0 ->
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

    result =
      if runtime_admission?(s, caller),
        do: Gate.begin_open(gate, s.openings[key], incoming, alive),
        else: {:error, :runtime_fenced}

    case result do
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
      if runtime_admission?(s, owner) and key == {authorization.id, authorization.stream},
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
    case {s.gates[key], s.openings[key]} do
      {%{owner: ^pid, ref: gate_ref, poisoned: false} = gate,
       %{connection: ^connection, caller: ^socket, ref: open_ref, generation: generation}} ->
        Process.demonitor(open_ref, [:flush])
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

      {%{owner: ^pid, ref: gate_ref, poisoned: false} = gate, nil} ->
        gate = Map.merge(gate, %{retiring: false, connection: connection})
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

  def handle_call({:gate, key, deadline}, {pid, _}, s) do
    assert_root_trusted!(s)

    cond do
      not runtime_admission?(s, pid) ->
        {:reply, {:error, :runtime_fenced}, s}

      s.maintenance ->
        {:reply, {:error, :root_maintenance}, s}

      Gate.acquire(s.gates[key], pid) == :owned ->
        {:reply, :ok, s}

      System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, :verification_deadline}, s}

      true ->
        reply_gate(s, key, pid)
    end
  end

  def handle_call({:recover_gate, key, deadline}, {pid, _}, s) do
    assert_root_trusted!(s)

    cond do
      not runtime_admission?(s, pid) ->
        {:reply, {:error, :runtime_fenced}, s}

      s.maintenance ->
        {:reply, {:error, :root_maintenance}, s}

      match?(%{owner: ^pid, poisoned: true}, s.gates[key]) ->
        {:reply, :ok, s}

      System.monotonic_time(:millisecond) >= deadline ->
        {:reply, {:error, :verification_deadline}, s}

      true ->
        recover_gate_current(s, key, pid)
    end
  end

  def handle_call({:verification_gate_finished, {id, _} = key, action}, {owner, _}, s) do
    assert_root_trusted!(s)

    finished =
      match?(%{owner: ^owner}, s.jobs[id]) and
        case action do
          :release -> is_nil(s.gates[key]) and is_nil(s.openings[key])
          :poison -> match?(%{owner: ^owner, poisoned: true}, s.gates[key])
          _ -> false
        end

    {:reply, finished, s}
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
        release_owned_gate(s, key, ref)

      _ ->
        {:reply, {:error, :gate_owner_required}, s}
    end
  end

  defp release_owned_gate(s, key, ref) do
    {id, name} = key
    path = Path.join([s.root, "acquisitions-v4", MedEx.Serialization.sha256(id), name])

    if Enum.any?(s.scopes, fn {_, scope} ->
         scope.path == path or String.starts_with?(scope.path, path <> "/")
       end) do
      {:reply, {:error, :gate_cleanup_unknown}, s}
    else
      release_gate(s, key, ref)
    end
  end

  defp release_gate(s, key, ref) do
    Process.demonitor(ref, [:flush])
    if opening = s.openings[key], do: Process.demonitor(opening.ref, [:flush])
    next = %{s | gates: Map.delete(s.gates, key), openings: Map.delete(s.openings, key)}
    {:reply, :ok, next}
  end

  defp dependencies_live?(s) do
    map_size(s.dependencies) == length(@dependencies) and
      Enum.all?(s.dependencies, fn {name, dep} ->
        Process.whereis(name) == dep.pid and Process.alive?(dep.pid)
      end)
  end

  defp monitored_child?(parent, child) when is_pid(parent) do
    case Process.info(parent, :monitors) do
      {:monitors, monitors} -> {:process, child} in monitors
      _ -> false
    end
  end

  defp monitored_child?(_, _), do: false

  defp recovery_active?(s),
    do: is_pid(s.recovery_owner) and Process.alive?(s.recovery_owner) and dependencies_live?(s)

  defp runtime_admission?(%{runtime_required: false}, _), do: true

  defp runtime_admission?(s, owner) do
    (s.reconciled and s.runtime != nil and Process.alive?(s.runtime.pid) and dependencies_live?(s)) or
      (owner == s.recovery_owner and recovery_active?(s))
  end

  defp fence_dependency(s, ref) do
    if (s.runtime != nil and s.runtime.ref == ref) or
         Enum.any?(s.dependencies, fn {_, dep} -> dep.ref == ref end),
       do: %{s | reconciled: false},
       else: s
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

  defp replaceable_source?(nil, _owner), do: true
  defp replaceable_source?(%{confirmed: true}, _owner), do: true
  # A dead caller (or a repeat from the same caller) is not proof that its
  # admission transaction can no longer commit. Retain the original reservation.
  defp replaceable_source?(_, _owner), do: false

  defp retain_confirmed_source(nil), do: nil
  defp retain_confirmed_source(%{confirmed: true} = prior), do: prior

  defp scope_allowed?(s, path, epoch, mode, pid) do
    inside =
      is_binary(path) and Path.expand(path) == path and
        (path == s.root or String.starts_with?(path, s.root <> "/"))

    inside and epoch == s.token and scope_mode_allowed?(s.maintenance, mode, pid)
  end

  defp scope_mode_allowed?(maintenance, mode, pid) do
    case {maintenance, mode} do
      {nil, mode} when mode in [:read, :write] -> true
      {%{owner: ^pid}, :read} -> true
      {%{token: claim}, {:read, claim}} when is_reference(claim) -> true
      _ -> false
    end
  end

  defp recovery_quiescent?(s) do
    not (s.unsafe_consumer or map_size(s.scopes) != 0 or map_size(s.consumers) != 0 or
           map_size(s.playbacks) != 0 or s.maintenance != nil or active_metadata_owners?(s) or
           Enum.any?(s.sessions, fn {_, source} -> not source.confirmed end) or
           (s.runtime != nil and Process.alive?(s.runtime.pid)))
  end

  defp recover_gate_current(s, key, pid) do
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
    if match?(%{owner: ^pid, ref: ^ref}, s.maintenance), do: System.halt(1)

    s =
      s
      |> scope_down(ref, pid)
      |> consumer_down(ref, pid, reason)
      |> playback_down(ref, pid)
      |> fence_dependency(ref)

    ids = for {key, row} <- s.latest, row.ref == ref, do: elem(key, 0)
    s = Enum.reduce(ids, s, &drop_latest(&2, &1))

    s = cancel_openings(s, ref)

    {:noreply,
     %{
       s
       | connections: drop_connections(s.connections, ref),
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

  def confirm_source(pid, binding) do
    identity =
      Map.take(binding, [
        :id,
        :encounter,
        :source_kind,
        :principal,
        :browser_session,
        :profile,
        :boot,
        :generation
      ])

    GenServer.call(pid, {:confirm_source, binding.id, identity}, 1_000)
  end

  def abandon_source(pid, id), do: GenServer.call(pid, {:abandon_source, id}, 1_000)

  def acquire_playback(pid, token, deadline),
    do: GenServer.call(pid, {:acquire_playback, token, deadline}, 1_000)

  def verification_retired?(pid, id, owner),
    do: GenServer.call(pid, {:verification_retired, id, owner}, 1_000)

  def verification_gate_finished?(pid, key, action),
    do: GenServer.call(pid, {:verification_gate_finished, key, action}, 1_000)

  def rearm_eligible(pid, id), do: GenServer.call(pid, {:rearm_eligible, id}, 1_000)

  def reserve_attempt(
        pid,
        id,
        fence,
        bytes,
        entries,
        purpose \\ :capture,
        deadline \\ System.monotonic_time(:millisecond) + 300_000
      ) do
    reserve_attempt_measured(pid, id, fence, bytes, entries, purpose, deadline, 2)
  end

  defp reserve_attempt_measured(pid, id, fence, bytes, entries, purpose, deadline, retries) do
    result =
      with {:ok, timeout} <- allocation_budget(deadline),
           {:ok, root, token, epoch} <- GenServer.call(pid, :allocation_context, timeout),
           {:ok, allocated, count} <- Filesystem.allocation(pid, root, token, deadline),
           {:ok, timeout} <- allocation_budget(deadline) do
        GenServer.call(
          pid,
          {:reserve_resources, id, fence, bytes, entries, token, epoch, allocated, count, purpose,
           deadline},
          timeout
        )
      end

    if Ledger.remeasure?(result, retries),
      do:
        reserve_attempt_measured(pid, id, fence, bytes, entries, purpose, deadline, retries - 1),
      else: result
  end

  def attempt_quiescent(pid, fence, outcome \\ :completed),
    do: GenServer.call(pid, {:resources_quiescent, fence, outcome}, 5_000)

  def verification_slot(pid, id, deadline \\ System.monotonic_time(:millisecond) + 300_000),
    do: verification_slot_measured(pid, id, deadline, 2)

  defp verification_slot_measured(pid, id, deadline, retries) do
    result =
      with {:ok, timeout} <- allocation_budget(deadline),
           {:ok, root, token, epoch} <- GenServer.call(pid, :allocation_context, timeout),
           {:ok, bytes, entries} <- Filesystem.allocation(pid, root, token, deadline),
           {:ok, timeout} <- allocation_budget(deadline) do
        GenServer.call(
          pid,
          {:verification_slot, id, token, epoch, bytes, entries, deadline},
          timeout
        )
      end

    if Ledger.remeasure?(result, retries),
      do: verification_slot_measured(pid, id, deadline, retries - 1),
      else: result
  end

  defp allocation_budget(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      remaining when remaining > 0 -> {:ok, min(1_000, remaining)}
      _ -> {:error, :admission_expired}
    end
  end

  def verification_done(pid, id), do: GenServer.call(pid, {:verification_done, id}, 1_000)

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
      RootLock.release(s.guardian, s.guardian_ref, s.guardian_token)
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
      Filesystem.verify_identity(s.root, s.uuid, s.uid) == :ok
  end

  defp verification_obligations?(s, owner) do
    Enum.any?(s.scopes, fn {_, v} -> v.owner == owner or Map.get(v, :parent) == owner end) or
      Enum.any?(s.gates, fn {_, v} -> v.owner == owner and not v.poisoned end) or
      Enum.any?(s.resources, fn {_, v} -> v.owner == owner and v.active end) or
      Enum.any?(s.openings, fn {_, v} -> v.owner == owner or v.caller == owner end)
  end

  defp rearm_quiescent?(s, id) do
    AcquisitionSessions.identifier?(id) and is_nil(s.jobs[id]) and
      is_nil(s.sessions[id]) and not rearm_active_obligations?(s, id)
  end

  defp rearm_active_obligations?(s, id) do
    acquisition_scope_live?(s, id) or
      Enum.any?(s.openings, fn {{other, _}, _} -> other == id end) or
      Enum.any?(s.gates, fn {{other, _}, _} -> other == id end) or
      Enum.any?(s.resources, fn {_, v} ->
        v.id == id and (v.active or Process.alive?(v.owner))
      end)
  end

  defp acquisition_scope_live?(s, id) do
    prefix = Path.join([s.root, "acquisitions-v4", MedEx.Serialization.sha256(id)])

    Enum.any?(s.scopes, fn {_, v} ->
      v.path == prefix or String.starts_with?(v.path, prefix <> "/")
    end)
  end

  defp retire_verification_slot(s, id, owner, ref) do
    if verification_obligations?(s, owner) do
      {:reply, {:error, :verification_cleanup_unknown}, s}
    else
      Process.demonitor(ref, [:flush])
      if consumer_ref = s.consumers[owner], do: Process.demonitor(consumer_ref, [:flush])

      {:reply, :ok,
       %{
         s
         | jobs: Map.delete(s.jobs, id),
           consumers: Map.delete(s.consumers, owner),
           allocation_epoch: s.allocation_epoch + 1
       }}
    end
  end

  # A live BEAM caller can be waiting for at most its latest synchronous
  # retirement result. This is a readback receipt, not a physical obligation.
  defp forget_scope_receipt(s, pid) do
    case Map.pop(s.scope_receipts, pid) do
      {nil, _} ->
        s

      {%{ref: ref}, remaining} ->
        Process.demonitor(ref, [:flush])
        %{s | scope_receipts: remaining}
    end
  end

  defp scope_down(s, ref, pid) do
    if Enum.any?(s.scopes, fn {_, c} -> c.ref == ref and c.owner == pid end),
      do: System.halt(1)

    if match?(%{ref: ^ref}, s.scope_receipts[pid]), do: forget_scope_receipt(s, pid), else: s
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

      map_size(consumers) == 0 and map_size(s.scopes) == 0 and not active and
          map_size(s.playbacks) == 0 ->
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
        Enum.map(s.sessions, fn {_, v} -> v.owner end)

    Enum.any?(metadata_owners, &(&1 != s.creator and Process.alive?(&1)))
  end

  defp wait_shutdown_message(s, deadline, remaining) do
    receive do
      {:DOWN, ref, :process, pid, reason} ->
        if ref == s.guardian_ref, do: System.halt(1)

        next =
          s |> scope_down(ref, pid) |> consumer_down(ref, pid, reason) |> playback_down(ref, pid)

        await_physical_shutdown(next, deadline)

      {:"$gen_call", from, {:med_ex_finish_consumer, scope, outcome}} ->
        {:reply, reply, next} = handle_call({:med_ex_finish_consumer, scope, outcome}, from, s)
        GenServer.reply(from, reply)
        await_physical_shutdown(next, deadline)

      {:"$gen_call", from, {:med_ex_consumer_status, _} = request} ->
        {:reply, reply, next} = handle_call(request, from, s)
        GenServer.reply(from, reply)
        await_physical_shutdown(next, deadline)

      {:release_playback, owner, token} ->
        await_physical_shutdown(release_playback(s, owner, token), deadline)
    after
      min(remaining, 100) -> await_physical_shutdown(s, deadline)
    end
  end

  defp verified_quiescence?(proof, s, prefix, expected) do
    proof[:scope] in [:full_journal, :quiescent_handoff] and proof[:root_owner] == self() and
      proof[:root_token] == s.token and proof[:root] == s.root and
      proof[:receipt] == prefix.receipt and match?({:ok, _}, MedEx.Receipt.parse(prefix.receipt)) and
      String.starts_with?(Path.expand(prefix.artifact_dir), expected) and Port.info(s.port) != nil
  end
end
