defmodule MedFabric.Handheld.Application do
  @moduledoc "Starts the supervisor for independently owned Handheld CLI tasks."
  use Application

  def start(_, _),
    do:
      Supervisor.start_link([{Task.Supervisor, name: MedFabric.Handheld.Tasks}],
        strategy: :one_for_one
      )
end

defmodule MedFabric.Handheld.Session do
  @moduledoc """
  Device admission, local production and bounded reconnect.
  Only authenticated host authority enables upload.
  """
  alias MedEx.{ContractRules, Serialization}

  alias MedFabric.Handheld.{
    DeviceControl,
    Diagnostics,
    Monitor,
    Paired,
    PLXAdapter,
    PLXPeripheral,
    Spool,
    Transport,
    Wire
  }

  alias MedFabric.Handheld.Spool.Metadata

  @frozen_phases ~w(settlement_pending finalizing sealed verification_blocked integrity_blocked)
  @max_events Metadata.max_records()
  @open_allowance 6_000

  @doc """
  Pure connection and source lifecycle. Durable recording truth remains
  in the spool and host journal.
  """
  def transition(state, event, now) when is_map(state) and is_integer(now) do
    transition_phase(state, {state.phase, event}, now)
  end

  defp transition_phase(state, {phase, {:admitted, binding, deadline, "capturing"}}, now)
       when phase in [:disconnected, :resuming] and deadline > now,
       do: admitted_state(state, binding, deadline)

  defp transition_phase(state, {phase, {:admitted, binding, deadline, remote_phase}}, now)
       when phase in [:disconnected, :resuming] and deadline > now and
              remote_phase in @frozen_phases,
       do:
         {:ok,
          %{state | phase: :finalizing, binding: binding, authority_deadline: nil, stopped: true}}

  defp transition_phase(state, {phase, :transport_lost}, _now)
       when phase in [:capturing, :draining, :finalizing],
       do: {:ok, %{state | phase: :disconnected, binding: nil, authority_deadline: nil}}

  defp transition_phase(state, {:disconnected, :resume}, _now),
    do: {:ok, %{state | phase: :resuming}}

  defp transition_phase(state, {:capturing, :source_stopped}, _now),
    do: {:ok, %{state | phase: :draining, stopped: true}}

  defp transition_phase(state, event, _now), do: later_transition(state, event)

  @doc """
  Choose capture or read-only finalization from authenticated phase and
  the exact known event inventory.
  """
  def admission_plan(profile, "capturing", _) when profile in ~w(paired_exam plx_spot_check),
    do: {:ok, :capture}

  def admission_plan("paired_exam", phase, _) when phase in @frozen_phases,
    do: {:ok, {:finalize, %{}}}

  def admission_plan("plx_spot_check", phase, inventory) when phase in @frozen_phases do
    with :ok <- valid_final_inventory(inventory) do
      {:ok,
       {:finalize,
        %{"count" => to_string(length(inventory)), "digest" => Serialization.digest(inventory)}}}
    end
  end

  def admission_plan(_, _, _), do: {:error, :invalid_admission_phase}

  @doc """
  Read the original PLX final inventory without creating, activating
  or reclaiming source evidence.
  """
  def final_inventory(root) do
    inventory = Spool.read_json(Path.join(root, "inventory.json"), :missing)
    sealed = Spool.read_json(Path.join([root, "events", "seal.json"]), :missing)

    result =
      case {inventory, sealed} do
        {:missing, :missing} -> {:error, :final_inventory_missing}
        {:missing, saved} -> {:ok, saved}
        {saved, :missing} -> {:ok, saved}
        {same, same} -> {:ok, same}
        _ -> {:error, :final_inventory_conflict}
      end

    with {:ok, saved} <- result, :ok <- valid_final_inventory(saved), do: {:ok, saved}
  end

  defp valid_final_inventory(inventory)
       when is_list(inventory) and length(inventory) <= @max_events do
    valid =
      Enum.all?(inventory, fn
        [id, digest] -> ContractRules.id?(id) and ContractRules.digest?(digest)
        _ -> false
      end)

    if valid and length(Enum.uniq_by(inventory, &hd/1)) == length(inventory),
      do: :ok,
      else: {:error, :invalid_final_inventory}
  end

  defp valid_final_inventory(_), do: {:error, :invalid_final_inventory}

  def run(config, profile) do
    unless profile in ["paired_exam", "plx_spot_check"],
      do: raise(Diagnostics.PermanentError, "invalid Handheld profile")

    :ok = validate_config(config)
    root = Path.join(config["spool_root"], config["acquisition"])
    {:ok, resources} = Supervisor.start_link([], strategy: :one_for_one, max_restarts: 0)
    hub = :ets.new(:handheld_session, [:set, :public])

    try do
      root_owner =
        case Supervisor.start_child(
               resources,
               Supervisor.child_spec({Spool, root: root, queue: "root", limit: 67_108_864},
                 id: :session_root
               )
             ) do
          {:ok, owner} ->
            owner

          {:error, {reason, _child}}
          when reason in [:corrupt_spool, :incompatible_spool, :unsafe_spool_root] ->
            raise Diagnostics.PermanentError, "invalid spool namespace"

          {:error, reason} ->
            exit(reason)
        end

      {identity, sources} = prepare_identity(config, profile, root, root_owner)
      initial = initial_admission(identity, sources)

      identity =
        identity |> Map.put("initial_admission", initial) |> Map.put("spool_owner", root_owner)

      execute(identity, sources, resources, hub)
    after
      stop_resources(resources)
      :ets.delete(hub)
    end
  rescue
    error ->
      Diagnostics.warning("session", error, __STACKTRACE__)
      exit(Diagnostics.shutdown_reason(error))
  catch
    :exit, cause ->
      Diagnostics.warning("session", cause, __STACKTRACE__)
      exit(Diagnostics.shutdown_reason(cause))

    kind, cause ->
      Diagnostics.warning("session", {kind, cause}, __STACKTRACE__)
      exit(Diagnostics.shutdown_reason({kind, cause}))
  end

  defp validate_config(config) do
    with true <- not Map.has_key?(config, "spool_limit"),
         true <- Enum.all?(~w(acquisition device encounter), &safe_id?(config[&1])),
         root when is_binary(root) <- config["spool_root"],
         true <- Path.type(root) == :absolute,
         seconds = config["seconds"] || 60,
         true <- is_integer(seconds) and seconds in 1..1800,
         seed = config["seed"] || 1,
         true <- is_integer(seed) and seed in 0..0xFFFFFFFF,
         {:ok, _} <- Transport.validate_config(config) do
      :ok
    else
      _ -> raise Diagnostics.PermanentError, "invalid Handheld configuration"
    end
  end

  defp safe_id?(value),
    do:
      is_binary(value) and byte_size(value) in 1..96 and
        Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  # This runs only under the invocation's exclusive spool guardian. The stable
  # identity is published before any authenticated hello, and never replaced.
  defp prepare_identity(config, profile, root, owner) do
    config = source_defaults(config)

    saved = read_prepared(Path.join(root, "identity.json"))
    marker = read_prepared(Path.join(root, "source_started.json"))
    existing = File.ls!(root) -- ["spool.lock", "namespace.json"]

    if saved == :missing and existing != [],
      do: raise(Diagnostics.PermanentError, "source artifacts without prepared identity")

    boot = if saved == :missing, do: Transport.operation_id(), else: saved["boot"]
    unless ContractRules.id?(boot), do: raise(Diagnostics.PermanentError, "invalid prepared boot")
    invocation = config |> Map.merge(%{"boot" => boot, "profile" => profile, "spool" => root})
    sources = if profile == "paired_exam", do: Paired.sources(invocation), else: %{}

    unless preflight(invocation, sources) == :ok,
      do: raise(Diagnostics.PermanentError, "invalid source configuration")

    identity = source_identity(invocation, sources)
    digest = Serialization.digest(identity)

    if saved != :missing and saved !== identity,
      do: raise(Diagnostics.PermanentError, "spool identity mismatch")

    origin = source_origin(marker, boot, digest, existing)

    install_source_identity(owner, identity, marker)

    {invocation
     |> Map.put("identity_digest", digest)
     |> Map.put("origin_us", origin)
     |> Map.put("resuming_source", not is_nil(origin)), sources}
  end

  defp install_source_identity(owner, identity, marker) do
    # Reconfirm exact installed bytes and directory durability on restart too.
    :ok = install_prepared(owner, "identity.json", identity)

    if marker != :missing, do: :ok = install_prepared(owner, "source_started.json", marker)
  end

  defp install_prepared(owner, name, value) do
    case Spool.install_metadata(owner, name, MedEx.CanonicalJSON.encode(value)) do
      :ok ->
        :ok

      {:error, :immutable_conflict} ->
        raise Diagnostics.PermanentError, "prepared metadata bytes conflict"

      {:error, reason} ->
        exit(reason)
    end
  end

  defp source_defaults(config) do
    config |> Map.put("seed", config["seed"] || 1) |> Map.put("seconds", config["seconds"] || 60)
  end

  defp source_identity(invocation, sources) do
    descriptors = Map.new(sources, fn {name, {_, spec}} -> {name, Serialization.to_map(spec)} end)

    Map.take(invocation, ~w(encounter device acquisition profile boot))
    |> Map.merge(%{
      "api_revision" => "3",
      "source_config" => source_config(invocation),
      "descriptor_digest" => Serialization.digest(descriptors)
    })
  end

  defp source_config(config) do
    %{
      "producer" =>
        if(config["profile"] == "paired_exam", do: "reference_rdp1_v3", else: "reference_plx_v3"),
      "seed" => config["seed"],
      "seconds" => config["seconds"],
      "variant" => config["variant"] == true,
      "reset" => config["reset"] == true,
      "gap" => config["gap"] || false,
      "preview" => config["preview"] == true,
      "spool_limits" => config["spool_limits"] || %{},
      "max_credit_frames" => config["max_credit_frames"] || 32,
      "max_credit_bytes" => config["max_credit_bytes"] || 262_144
    }
    |> Serialization.to_map()
  end

  defp source_origin(:missing, _boot, _digest, existing) do
    if existing -- ["identity.json", "result.json"] != [],
      do: raise(Diagnostics.PermanentError, "source artifacts without start witness")

    nil
  end

  defp source_origin(
         %{"boot" => boot, "identity_digest" => digest, "origin_us" => origin} = marker,
         boot,
         digest,
         _existing
       )
       when map_size(marker) == 3 do
    case Serialization.parse_uint64(origin) do
      {:ok, at} when at > 0 -> at
      _ -> raise Diagnostics.PermanentError, "invalid source origin"
    end
  end

  defp source_origin(_, _, _, _),
    do: raise(Diagnostics.PermanentError, "spool source marker mismatch")

  defp read_prepared(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :missing

      {:ok, %{type: :regular}} ->
        with {:ok, bytes, _} <- MedEx.Storage.File.read_bounded_regular_file(path, 16_384),
             {:ok, value} when is_map(value) <-
               MedEx.CanonicalJSON.decode(bytes, MedEx.CanonicalJSON.limits(16_384, 512)),
             true <- MedEx.CanonicalJSON.encode(value) == bytes do
          value
        else
          _ -> raise Diagnostics.PermanentError, "invalid prepared spool metadata"
        end

      _ ->
        raise Diagnostics.PermanentError, "unsafe prepared spool metadata"
    end
  end

  defp hello(config, sources) do
    Map.merge(Map.take(config, ~w(acquisition encounter profile boot)), %{
      "api_revision" => 3,
      "descriptors" =>
        Map.new(sources, fn {name, {_, spec}} -> {name, Serialization.to_map(spec)} end),
      "max_credit_frames" => config["max_credit_frames"] || 32,
      "max_credit_bytes" => config["max_credit_bytes"] || 262_144
    })
  end

  defp initial_admission(config, sources) do
    deadline = System.monotonic_time(:millisecond) + @open_allowance

    case Transport.connect(config, "control", deadline) do
      {:ok, socket} ->
        try do
          started = System.monotonic_time(:millisecond)

          with {:ok, reply} <-
                 Transport.request_until(socket, "hello", hello(config, sources), deadline),
               {:ok, admission} <- validate_admission(reply, config, started) do
            admission
          else
            failure ->
              raise ArgumentError, "Handheld admission refused: #{Diagnostics.reason(failure)}"
          end
        after
          Transport.close(socket)
        end

      failure ->
        raise ArgumentError, "Handheld admission unavailable: #{Diagnostics.reason(failure)}"
    end
  end

  defp execute(%{"initial_admission" => %{"phase" => phase}} = config, sources, _resources, hub)
       when phase in @frozen_phases do
    # The original guardian stays held; frozen admission never activates queues.
    root_owner = config["spool_owner"]

    deadline = System.monotonic_time(:millisecond) + 65_000
    config = config |> Map.put("hub", hub) |> Map.put("session_deadline", deadline)
    :ok = stop_capture(hub)
    state = %{phase: :disconnected, binding: nil, authority_deadline: nil, stopped: true}
    outcome = connect(config, sources, %{}, nil, hub, state)
    if match?({:error, _}, outcome), do: Diagnostics.warning("session", outcome)
    report = session_report(config, outcome, %{})
    :ok = Spool.write_metadata(root_owner, "result.json", JSON.encode!(report))
    report
  end

  defp execute(config, sources, resources, hub) do
    root = config["spool"]

    root_owner = config["spool_owner"]
    resuming = config["resuming_source"]

    config = witness_source_start(config, root_owner, resuming)

    {:ok, quotas} = spool_quotas(config, sources)

    spool =
      Map.new(quotas, fn {name, bytes, records} ->
        {:ok, pid} =
          Supervisor.start_child(
            resources,
            Supervisor.child_spec(
              {Spool,
               root: root,
               root_owner: root_owner,
               queue: name,
               limit: bytes,
               record_limit: records},
              id: {:queue, name}
            )
          )

        {name, pid}
      end)

    for {name, {_, spec}} <- sources, do: :ok = Spool.register(spool[name], spec)
    control = start_control(config, sources, resources, hub)
    monitor = start_monitor(config, sources, resources, hub)
    if control, do: Process.monitor(control)

    {:ok, pool} = Supervisor.start_child(resources, {Task.Supervisor, []})

    if resuming do
      for {name, {_, spec}} <- sources,
          do: :ok = Paired.interrupt_after_restart(config, spool[name], name, spec)
    end

    session_deadline =
      System.monotonic_time(:millisecond) +
        min((config["seconds"] || 60) * 1000 + 65_000, 1_800_000)

    config = config |> Map.put("hub", hub) |> Map.put("session_deadline", session_deadline)
    initial = config["initial_admission"]

    :ets.insert(hub, [
      {:authority, initial["binding"], min(initial["authority_deadline"], session_deadline)},
      {:production_deadline, min(initial["authority_deadline"], session_deadline)}
    ])

    tasks =
      for {name, source} <- sources, not resuming do
        Task.Supervisor.async(pool, fn ->
          Paired.produce(config, spool[name], monitor, hub, name, source)
        end)
      end

    resume_or_collect_events(config, spool, resuming)
    state = %{phase: :disconnected, binding: nil, authority_deadline: nil, stopped: resuming}

    outcome = connect(config, sources, spool, monitor, hub, state)
    # Report before producer cleanup or a spool stats call can fail independently.
    if match?({:error, _}, outcome), do: Diagnostics.warning("session", outcome)
    :ets.insert(hub, {:stop, true})
    Task.await_many(tasks, 35_000)

    report = session_report(config, outcome, spool)

    :ok = Spool.write_metadata(root_owner, "result.json", JSON.encode!(report))
    report
  end

  defp witness_source_start(config, _root_owner, true), do: config

  defp witness_source_start(config, root_owner, false) do
    if System.monotonic_time(:millisecond) >= config["initial_admission"]["authority_deadline"],
      do: exit(:authority_expired)

    # Witness before queue activation or producer dispatch. A crash after this
    # point must never start a new physical source for this identity.
    at = System.system_time(:microsecond)
    mono = System.monotonic_time(:microsecond)

    witness = %{
      "boot" => config["boot"],
      "identity_digest" => config["identity_digest"],
      "origin_us" => to_string(at)
    }

    :ok = install_prepared(root_owner, "source_started.json", witness)

    config |> Map.put("origin_us", at) |> Map.put("origin_mono_us", mono)
  end

  defp resume_or_collect_events(%{"profile" => "plx_spot_check", "spool" => root}, _spool, true) do
    # Never reread a peripheral following a durable may-have-started witness.
    # Partial local records remain retained if final inventory is absent.
    {:ok, _} = final_inventory(root)
  end

  defp resume_or_collect_events(%{"profile" => "plx_spot_check"} = config, spool, false) do
    if System.monotonic_time(:millisecond) >= config["initial_admission"]["authority_deadline"],
      do: exit(:authority_expired)

    collect(config, spool["events"])
  end

  defp resume_or_collect_events(_config, _spool, _resuming), do: :ok

  defp connect(config, sources, spool, monitor, hub, state) do
    {:ok, state} = transition(state, :resume, System.monotonic_time(:millisecond))

    result =
      connect_once(config, sources, spool, monitor, hub, state)

    case result do
      {:ok, digest} when is_binary(digest) ->
        {:ok, digest}

      {:error, {phase, _}} = blocked when phase in ~w(verification_blocked integrity_blocked) ->
        :ets.insert(hub, {:stop, true})
        blocked

      {:error, reason} = failure
      when reason in [
             :final_inventory_missing,
             :final_inventory_conflict,
             :invalid_final_inventory,
             :invalid_admission_phase,
             :phase_regression,
             :connection_retirement_unconfirmed
           ] ->
        :ets.insert(hub, {:stop, true})
        failure

      {:error, reason}
      when reason in [:denied, :permanent_source_refusal, :device_control_lost] ->
        :ets.insert(hub, [{:stop, true}, {:stop_reason, to_string(reason)}])
        {:error, reason}

      failure ->
        failure =
          if match?({:ok, _}, failure), do: {:error, :unexpected_session_reply}, else: failure

        reconnect(config, sources, spool, monitor, hub, state, {:retry, failure})
    end
  catch
    :throw, :connection_retirement_unconfirmed ->
      :ets.delete(hub, :authority)
      :ets.insert(hub, {:stop, true})
      {:error, :connection_retirement_unconfirmed}

    :exit, reason ->
      Diagnostics.warning("connection_exit", reason, __STACKTRACE__)
      :ets.delete(hub, :authority)
      reconnect(config, sources, spool, monitor, hub, state, {:after_exit, reason})
  end

  defp reconnect(config, sources, spool, monitor, hub, state, {mode, cause}) do
    # A connection can survive many lease renewals. Read the last authenticated
    # production deadline only now, not the one that preceded connect_once/5.
    deadline = reconnect_deadline(hub, config["session_deadline"])
    remaining = deadline - System.monotonic_time(:millisecond)
    Diagnostics.warning("reconnect mode=#{mode} remaining_ms=#{remaining}", cause)

    if remaining <= 0 do
      if mode == :retry, do: :ets.insert(hub, {:stop, true})
      {:error, {:resume_deadline, cause}}
    else
      backoff = min(5_000, 250 * Integer.pow(2, min(config["reconnect_attempt"] || 0, 5)))

      Process.sleep(
        min(
          max(0, deadline - System.monotonic_time(:millisecond)),
          backoff + :rand.uniform(max(1, div(backoff, 5)))
        )
      )

      connect(
        Map.update(config, "reconnect_attempt", 1, &(&1 + 1)),
        sources,
        spool,
        monitor,
        hub,
        %{state | phase: :disconnected, binding: nil, authority_deadline: nil}
      )
    end
  end

  @doc false
  def reconnect_deadline(hub, session_deadline) do
    case {:ets.member(hub, :finalization_only), :ets.lookup(hub, :production_deadline)} do
      {false, [{:production_deadline, authority_deadline}]} ->
        min(session_deadline, authority_deadline)

      _ ->
        session_deadline
    end
  end

  @doc false
  def open_deadline(hub, binding, session_deadline, now) do
    case :ets.lookup(hub, :authority) do
      [{:authority, ^binding, authority_deadline}] ->
        open_budget(authority_deadline, session_deadline, now)

      _ ->
        {:error, :authority_expired}
    end
  rescue
    ArgumentError -> {:error, :authority_expired}
  end

  @doc "Pure local open budget; no peer timestamp or duration is accepted."
  def open_budget(authority_deadline, session_deadline, now)
      when is_integer(authority_deadline) and is_integer(session_deadline) and is_integer(now) do
    deadline = min(now + @open_allowance, min(authority_deadline, session_deadline))
    if now < deadline, do: {:ok, deadline}, else: {:error, :authority_expired}
  end

  def open_budget(_, _, _), do: {:error, :authority_expired}

  @doc false
  def validate_open_reply(hub, binding, deadline, reply, now) do
    with {:ok, _} <- Transport.remaining(deadline, now),
         [{:authority, ^binding, authority_deadline}] <- :ets.lookup(hub, :authority),
         true <- is_integer(authority_deadline) and now < authority_deadline,
         true <- is_map(reply) and is_map(reply["binding"]),
         true <-
           Map.take(reply["binding"], ~w(acquisition profile generation)) ==
             Map.take(binding, ~w(acquisition profile generation)) do
      :ok
    else
      {:error, :timeout} -> {:error, :open_deadline_elapsed}
      _ -> {:error, :stale_open_reply}
    end
  rescue
    ArgumentError -> {:error, :stale_open_reply}
  end

  defp validate_admission(reply, config, started) do
    with %{
           "type" => "admitted",
           "binding" => binding,
           "credit_frames" => frames,
           "credit_bytes" => bytes,
           "authority_ms" => duration
         } <- reply,
         true <-
           is_map(binding) and
             Enum.sort(Map.keys(binding)) ==
               Enum.sort(~w(acquisition profile generation connection)),
         true <-
           binding["acquisition"] == config["acquisition"] and
             binding["profile"] == config["profile"],
         true <- ContractRules.id?(binding["connection"]),
         {:ok, generation} <- Serialization.parse_uint64(binding["generation"]),
         true <- generation in 1..0x7FFFFFFFFFFFFFFF and is_integer(frames) and frames in 1..32,
         true <- is_integer(bytes) and bytes in 1..262_144,
         true <- is_integer(duration) and duration in 1..30_000,
         true <- started + duration > System.monotonic_time(:millisecond),
         true <- reply["phase"] in ["capturing" | @frozen_phases],
         true <- is_binary(reply["lease"]) and byte_size(reply["lease"]) in 16..512 do
      {:ok, Map.put(reply, "authority_deadline", started + duration)}
    else
      _ -> {:error, :invalid_admission}
    end
  end

  defp paired(config, socket, spool, monitor, hub, sources, admission, state) do
    with :ok <- record_anchors(socket, admission) do
      {:ok, uploads} = Task.Supervisor.start_link()

      try do
        tasks =
          for {name, {_, spec}} <- sources do
            budget =
              open_deadline(
                hub,
                admission["binding"],
                config["session_deadline"],
                System.monotonic_time(:millisecond)
              )

            Task.Supervisor.async_nolink(uploads, fn ->
              result =
                with {:ok, deadline} <- budget,
                     do: Paired.upload(config, spool[name], admission, name, spec, deadline)

              if result != :ok, do: Diagnostics.warning("upload_#{name}", result)
              result
            end)
          end

        if config["preview"] == true do
          budget =
            open_deadline(
              hub,
              admission["binding"],
              config["session_deadline"],
              System.monotonic_time(:millisecond)
            )

          Task.Supervisor.start_child(uploads, fn ->
            with {:ok, deadline} <- budget, do: monitor_feed(config, admission, hub, deadline)
          end)
        end

        with :ok <- control(config, socket, monitor, hub, tasks, admission, 0),
             {:ok, state} <-
               if(state.phase == :capturing,
                 do: transition(state, :source_stopped, System.monotonic_time(:millisecond)),
                 else: {:ok, state}
               ),
             {:ok, state} <-
               transition(state, :durably_drained, System.monotonic_time(:millisecond)),
             {:ok, %{"type" => "sealed", "digest" => digest}} <-
               await_finalization(
                 socket,
                 admission["binding"],
                 %{},
                 config["session_deadline"],
                 hub
               ),
             {:ok, _} <-
               transition(state, {:sealed, digest}, System.monotonic_time(:millisecond)) do
          {:ok, digest}
        end
      after
        :ets.delete(hub, :authority)
        retire_connection!(spool, admission["binding"], uploads)
      end
    end
  end

  defp record_anchors(socket, %{"binding" => binding}) do
    Enum.reduce_while(["audio", "ecg"], :ok, fn name, :ok ->
      case request(socket, binding, "anchor", %{
             "stream" => name,
             "method" => "fixture_acquisition_tick",
             "sample_index" => "0",
             "tick" => "8640000",
             "error_us" => "2"
           }) do
        {:ok, %{"type" => "recorded"}} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:anchor_outcome_unknown, reason}}}
        _ -> {:halt, {:error, :anchor_outcome_unknown}}
      end
    end)
  end

  defp current_control(hub, binding) do
    case :ets.lookup(hub, :authority) do
      [{:authority, ^binding, deadline}] ->
        if System.monotonic_time(:millisecond) < deadline,
          do: :ok,
          else: {:error, :authority_expired}

      _ ->
        {:error, :authority_expired}
    end
  end

  defp control(config, socket, monitor, hub, tasks, admission, iteration) do
    {active, error} =
      Enum.reduce(Task.yield_many(tasks, 0), {[], nil}, fn
        {task, nil}, {active, error} ->
          {[task | active], error}

        {_, {:ok, :ok}}, acc ->
          acc

        {_, {:exit, reason}}, {active, _} ->
          Diagnostics.warning("upload_task_exit", reason)
          {active, :connection_retirement_unconfirmed}

        {_, {:ok, {:error, :connection_retirement_unconfirmed}}}, {active, _} ->
          {active, :connection_retirement_unconfirmed}

        {_, {:ok, {:error, {:stream_open, :connection_retirement_unconfirmed}}}}, {active, _} ->
          {active, :connection_retirement_unconfirmed}

        {_, _}, {active, :connection_retirement_unconfirmed} ->
          {active, :connection_retirement_unconfirmed}

        {_, {:ok, {:error, {:stream_open, reason}}}}, {active, _}
        when reason in [:denied, :permanent_source_refusal] ->
          :ets.insert(hub, {:stop, true})
          {active, reason}

        {_, {:ok, {:error, :denied}}}, {active, _} ->
          :ets.insert(hub, {:stop, true})
          {active, :denied}

        {_, {:ok, {:error, :permanent_source_refusal}}}, {active, _} ->
          :ets.insert(hub, {:stop, true})
          {active, :permanent_source_refusal}

        {_, {:ok, {:interrupted, reason}}}, {active, _} ->
          :ets.insert(hub, {:stop, true})
          {active, {:interrupted, reason}}

        {_, {:ok, failure}}, {active, _} ->
          {active, {:stream_disconnected, failure}}
      end)

    cond do
      error != nil ->
        {:error, error}

      active == [] ->
        with :ok <- control_alive(hub),
             do: submit_monitor_results(socket, admission["binding"], 1)

      true ->
        control_active(config, socket, monitor, hub, active, admission, iteration)
    end
  end

  defp poll(socket, admission, config, hub) do
    started = System.monotonic_time(:millisecond)
    nonce = Transport.operation_id()

    with {:ok, reply} <- request(socket, admission["binding"], "heartbeat", %{"nonce" => nonce}),
         :ok <- heartbeat_identity(reply, nonce, config, admission),
         remaining = reply["remaining_ms"],
         :ok <- heartbeat_deadline(remaining, started) do
      deadline = min(started + remaining, config["session_deadline"])

      :ets.insert(hub, [
        {:authority, admission["binding"], deadline},
        {:production_deadline, deadline}
      ])

      command_remaining =
        if reply["type"] == "state_query",
          do: remaining,
          else: reply["command_remaining_ms"] || remaining

      if is_integer(command_remaining) and command_remaining in 1..30_000 do
        {:ok, reply,
         %{
           nonce: nonce,
           boot: config["boot"],
           generation: reply["generation"],
           deadline: min(deadline, started + command_remaining),
           binding: admission["binding"]
         }}
      else
        {:error, :invalid_command_authority}
      end
    else
      {:error, reason} ->
        :ets.delete(hub, :authority)
        {:error, {:authority_expired, reason}}
    end
  end

  defp heartbeat_identity(reply, nonce, config, admission) do
    if reply["nonce"] == nonce and reply["generation"] == admission["binding"]["generation"] and
         reply["boot"] == config["boot"],
       do: :ok,
       else: {:error, :heartbeat_identity_mismatch}
  end

  defp heartbeat_deadline(remaining, started)
       when is_integer(remaining) and remaining in 1..30_000 do
    if started + remaining > System.monotonic_time(:millisecond),
      do: :ok,
      else: {:error, :heartbeat_deadline_elapsed}
  end

  defp heartbeat_deadline(_, _), do: {:error, :invalid_heartbeat_duration}

  defp monitor_response(%{"type" => type, "command" => command}, authority, _monitor, hub)
       when type in ["command", "state_query"] do
    operation = if type == "command", do: :apply, else: :readback
    # Readback may describe exact older command history; it cannot apply an old command.
    authority =
      if operation == :readback,
        do: %{authority | generation: command["generation"]},
        else: authority

    control =
      case :ets.lookup(hub, :device_control) do
        [{:device_control, pid}] -> pid
        _ -> nil
      end

    case DeviceControl.control(control, hub, operation, command, authority) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Diagnostics.warning("device_command", reason)
        :ok
    end
  end

  defp monitor_response(%{"type" => "heartbeat_reply"}, _, _, _), do: :ok
  defp monitor_response(_, _, _, _), do: {:error, :unexpected_heartbeat}
  defp submit_monitor_results(_, _, 0), do: :ok

  defp submit_monitor_results(socket, binding, budget) do
    receive do
      {:med_ex_monitor, _ticket, result} ->
        case request(socket, binding, "result", result) do
          {:ok, %{"type" => "result_saved"}} ->
            submit_monitor_results(socket, binding, budget - 1)

          {:error, reason} ->
            {:error, {:command_result_unknown, reason}}

          _ ->
            {:error, :command_result_unknown}
        end
    after
      0 -> :ok
    end
  end

  defp record_clock_probes(config, socket, binding) do
    for name <- ["audio", "ecg"] do
      with {:ok, %{"type" => "probe", "id" => id}} <-
             request(socket, binding, "probe", %{"stream" => name}) do
        d2 = Paired.device_us(config, name)

        request(socket, binding, "probe_reply", %{
          "id" => id,
          "d2" => to_string(d2),
          "d3" => to_string(Paired.device_us(config, name))
        })
      end
    end

    :ok
  end

  defp request(socket, binding, type, body, timeout \\ 6_000) do
    with {:ok, reply} <-
           Transport.request(socket, type, Map.put(body, "binding", binding), timeout),
         true <- reply["binding"] == binding do
      {:ok, reply}
    else
      false ->
        Diagnostics.warning("request_#{type}", :stale_binding)
        {:error, :stale_binding}

      error ->
        error
    end
  end

  defp monitor_feed(config, admission, hub, deadline) do
    with :ok <- current_control(hub, admission["binding"]),
         {:ok, socket} <- Transport.connect(config, "monitor", deadline) do
      try do
        fields = %{
          "binding" => admission["binding"],
          "lease" => admission["lease"],
          "acquisition" => admission["binding"]["acquisition"],
          "generation" => admission["binding"]["generation"]
        }

        with {:ok, %{"type" => "monitor_credit", "binding" => binding} = reply} <-
               Transport.request_until(socket, "open_monitor", fields, deadline),
             :ok <-
               validate_open_reply(
                 hub,
                 admission["binding"],
                 deadline,
                 reply,
                 System.monotonic_time(:millisecond)
               ) do
          :ets.insert(hub, {:monitor_transport, self()})
          send_latest(socket, binding, admission["binding"], hub, nil)
        else
          failure ->
            Diagnostics.warning("optional_monitor_open", failure)
            :ok
        end
      after
        Transport.close(socket)
      end
    end
  catch
    :exit, reason ->
      Diagnostics.warning("optional_monitor_exit", reason, __STACKTRACE__)
      :ok
  end

  defp send_latest(socket, binding, control_binding, hub, last) do
    if :ets.member(hub, :stop) or current_control(hub, control_binding) != :ok do
      :ok
    else
      case :ets.lookup(hub, :latest) do
        [{:latest, batch_id, at, frames}] when batch_id != last ->
          send_latest_batch(socket, binding, control_binding, hub, batch_id, at, frames)

        _ ->
          :ets.delete(hub, :monitor_transport_wake)
          send_latest_after_clear(socket, binding, control_binding, hub, last)
      end
    end
  rescue
    ArgumentError -> :ok
  end

  defp send_latest_after_clear(socket, binding, control_binding, hub, last) do
    # Clear then reread: a racing publication is either visible or leaves one wake.
    case :ets.lookup(hub, :latest) do
      [{:latest, batch_id, at, frames}] when batch_id != last ->
        send_latest_batch(socket, binding, control_binding, hub, batch_id, at, frames)

      _ ->
        receive do
          :monitor_ready -> send_latest(socket, binding, control_binding, hub, last)
          :stop -> :ok
        after
          monitor_wait(hub, control_binding) ->
            send_latest(socket, binding, control_binding, hub, last)
        end
    end
  end

  defp monitor_wait(hub, binding) do
    case :ets.lookup(hub, :authority) do
      [{:authority, ^binding, deadline}] -> max(0, deadline - System.monotonic_time(:millisecond))
      _ -> 0
    end
  end

  defp collect(config, spool) do
    file = Path.join(config["spool"], "inventory.json")

    unless File.exists?(file) do
      peripheral = PLXPeripheral.new() |> PLXPeripheral.subscribe()
      {:ok, _} = PLXAdapter.features(PLXPeripheral.read_features())
      provisional = PLXPeripheral.provisional_notification(peripheral)
      {:ok, %{measurement_status: %{set: [:ongoing]}}} = PLXAdapter.continuous(provisional)
      :ok = Spool.write_metadata(config["spool_owner"], "provisional.bin", provisional)
      {peripheral, {:indications, records}} = PLXPeripheral.racp(peripheral, <<1, 1>>)

      {entries, _} =
        Enum.map_reduce(Enum.with_index(records), nil, fn {raw, sequence}, prior ->
          event = collect_event(config, spool, raw, sequence, prior)

          {[event["event_id"], Serialization.digest(event)], event["event_id"]}
        end)

      {_, <<6, 0, 1, 1>>} = PLXPeripheral.complete(peripheral)
      :ok = Spool.write_metadata(config["spool_owner"], "inventory.json", JSON.encode!(entries))
    end
  end

  defp upload_events(config, socket, spool, admission) do
    binding = admission["binding"]

    with {:ok, inventory} <- final_inventory(config["spool"]),
         :ok <- Spool.event_activate(spool, binding),
         {:ok, response} <- finish_events(config, socket, binding, inventory),
         {:ok, digest} <- seal_events(response, config, socket, spool, binding, inventory),
         true <- ContractRules.digest?(digest),
         :ok <- Spool.event_seal(spool, binding, inventory) do
      {:ok, digest}
    else
      false -> {:error, :invalid_manifest_digest}
      {:error, _} = error -> error
      _ -> {:error, :unexpected_collection_reply}
    end
  end

  defp seal_events(%{"type" => "sealed", "digest" => digest}, _, _, _, _, _), do: {:ok, digest}

  defp seal_events(%{"type" => "inventory_pending"}, config, socket, spool, binding, inventory) do
    with :ok <- transfer_events(config, socket, spool, binding, inventory),
         {:ok, %{"type" => "sealed", "digest" => digest}} <-
           finish_events(config, socket, binding, inventory) do
      {:ok, digest}
    end
  end

  defp seal_events(_, _, _, _, _, _), do: {:error, :unexpected_collection_reply}

  defp finish_events(config, socket, binding, inventory) do
    await_finalization(
      socket,
      binding,
      %{"count" => to_string(length(inventory)), "digest" => Serialization.digest(inventory)},
      min(config["session_deadline"], System.monotonic_time(:millisecond) + 35_000),
      config["hub"]
    )
  end

  defp transfer_events(config, socket, spool, binding, inventory) do
    Enum.reduce_while(Enum.with_index(inventory), :ok, fn {[id, expected], sequence}, :ok ->
      with :ok <- current_control(config["hub"], binding),
           {:ok, bytes} <- Spool.get(spool, "events", sequence),
           {:ok, %{"type" => "durable", "event_id" => ^id, "fingerprint" => ^expected}} <-
             request(socket, binding, "measurement", %{"event" => JSON.decode!(bytes)}),
           :ok <- current_control(config["hub"], binding),
           :ok <- Spool.event_ack(spool, binding, sequence, id, expected) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :event_outcome_unknown}}
      end
    end)
  end

  @doc false
  def stop_resources(resources) do
    if Process.alive?(resources) do
      for {_, pool, _, modules} <- Supervisor.which_children(resources),
          is_pid(pool),
          modules == [Task.Supervisor],
          producer <- Task.Supervisor.children(pool),
          do: Process.unlink(producer)

      Supervisor.stop(resources)
    end
  end

  defp admitted_state(state, binding, deadline) do
    {:ok,
     %{
       state
       | phase: if(state.stopped, do: :draining, else: :capturing),
         binding: binding,
         authority_deadline: deadline
     }}
  end

  defp sealed_state(state, digest) do
    if ContractRules.digest?(digest),
      do: {:ok, %{state | phase: :complete}},
      else: {:error, :invalid_terminal}
  end

  defp later_transition(state, {:draining, :durably_drained}),
    do: {:ok, %{state | phase: :finalizing}}

  defp later_transition(state, {:finalizing, {:sealed, digest}}), do: sealed_state(state, digest)

  defp later_transition(state, {phase, :authority_lost})
       when phase not in [:complete, :interrupted],
       do:
         {:ok,
          %{state | phase: :interrupted, binding: nil, authority_deadline: nil, stopped: true}}

  defp later_transition(_, _), do: {:error, :invalid_session_transition}

  defp start_control(config, sources, resources, hub) do
    if sources != %{} do
      {_, source} = Map.fetch!(sources, "audio")

      {:ok, pid} =
        Supervisor.start_child(
          resources,
          {DeviceControl,
           {config |> Map.take(~w(spool spool_owner)) |> Map.put("source", source),
            config["boot"], hub}}
        )

      pid
    end
  end

  defp control_alive(hub) do
    case :ets.lookup(hub, :device_control) do
      [{:device_control, pid}] ->
        if Process.alive?(pid), do: :ok, else: {:error, :device_control_lost}

      _ ->
        {:error, :device_control_lost}
    end
  end

  defp invalidate_spools(spools, binding) do
    results =
      Enum.map(spools, fn {_, pid} ->
        checked_cleanup(fn -> Spool.invalidate(pid, binding) end)
      end)

    if Enum.all?(results, &(&1 == :ok)), do: :ok, else: throw(:connection_retirement_unconfirmed)
  end

  defp retire_connection!(spools, binding, uploads) do
    invalidated = checked_cleanup(fn -> invalidate_spools(spools, binding) end)
    stopped = checked_cleanup(fn -> Supervisor.stop(uploads) end)

    unless invalidated == :ok and stopped == :ok and not Process.alive?(uploads),
      do: throw(:connection_retirement_unconfirmed)
  end

  defp checked_cleanup(fun) do
    fun.()
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp stop_capture(hub) do
    :ets.insert(hub, [{:stop, true}, {:finalization_only, true}])
    :ets.delete(hub, :authority)
    :ets.delete(hub, :production_deadline)
    :ok
  end

  defp await_finalization(socket, binding, fields, deadline, hub) do
    operation = Transport.operation_id()
    poll_finalization(socket, binding, Map.put(fields, "operation_id", operation), deadline, hub)
  end

  defp poll_finalization(socket, binding, fields, deadline, hub) do
    with true <- System.monotonic_time(:millisecond) < deadline,
         {:ok, reply} <- request(socket, binding, "finish_acquisition", fields, 6_000) do
      if reply["type"] in @frozen_phases, do: stop_capture(hub)

      case reply["type"] do
        "sealed" ->
          {:ok, reply}

        phase when phase in ~w(settlement_pending finalizing) ->
          Process.sleep(1_000)
          poll_finalization(socket, binding, fields, deadline, hub)

        phase when phase in ~w(verification_blocked integrity_blocked) ->
          {:error, {phase, reply["reason"]}}

        _ ->
          {:ok, reply}
      end
    else
      false -> {:error, :finalization_deadline}
      error -> error
    end
  end

  @doc """
  Pure source descriptor, current SDK limits, wire and local quota
  preflight before admission.
  """
  def preflight(config, sources) do
    with {:ok, quotas} <- spool_quotas(config, sources),
         {:ok, _} <-
           Wire.encode(
             "hello",
             Map.put(hello(config, sources), "operation_id", String.duplicate("p", 96))
           ),
         :ok <- preflight_events(config, sources, quotas) do
      Enum.reduce_while(sources, :ok, &preflight_stream(config, quotas, &1, &2))
    end
  end

  defp preflight_stream(config, quotas, {name, {_, spec}}, :ok) do
    selected = spec.capabilities.max_payload_bytes
    batch_records = if name == "audio" and config["variant"] != true, do: 5, else: 1
    {^name, quota, _} = List.keyfind(quotas, name, 0)

    binding = %{
      "acquisition" => config["acquisition"],
      "profile" => config["profile"],
      "generation" => "9223372036854775807",
      "connection" => String.duplicate("c", 96),
      "stream" => name,
      "fence" => String.duplicate("f", 96),
      "journal_id" => String.duplicate("j", 96)
    }

    gap = %{
      "binding" => binding,
      "operation_id" => "gap-" <> String.duplicate("g", 92),
      "id" => String.duplicate("g", 92),
      "first" => "0",
      "end" => "18446744073709551615",
      "first_sequence" => "0",
      "next_sequence" => "18446744073709551615",
      "irreversible" => true,
      "cause" => String.duplicate("r", 96)
    }

    with {:ok, _} <-
           MedEx.RecordingPlan.preflight(
             stream: spec,
             fence: binding["fence"],
             limits: %{max_frame_payload_bytes: selected, pending_frames: 16}
           ),
         {:ok, _} <-
           Wire.encode("open_stream", %{
             "binding" => Map.take(binding, ~w(acquisition profile generation connection)),
             "operation_id" => String.duplicate("o", 96),
             "stream" => name,
             "descriptor_ref" => spec.descriptor_ref,
             "lease" => String.duplicate("l", 512),
             "max_credit_frames" => config["max_credit_frames"] || 32,
             "max_credit_bytes" => config["max_credit_bytes"] || 262_144
           }),
         {:ok, gap_bytes} <- Wire.encode("gap", gap),
         true <- selected + 48 <= (config["max_credit_bytes"] || 262_144),
         true <- byte_size(gap_bytes) <= (config["max_credit_bytes"] || 262_144),
         true <- batch_records * (selected + 52) + 40 + 1_048_576 <= quota do
      {:cont, :ok}
    else
      _ -> {:halt, {:error, :profile_message_limit}}
    end
  end

  defp spool_quotas(config, sources) do
    maxima =
      if sources == %{},
        do: [{"events", 67_108_864, @max_events}],
        else: [{"audio", 62_914_560, 90_000}, {"ecg", 4_194_304, 10_000}]

    selected = config["spool_limits"] || %{}

    if is_map(selected) and Enum.all?(selected, &valid_quota?(&1, maxima)) do
      {:ok,
       Enum.map(maxima, fn {name, bytes, records} ->
         {name, selected[name] || bytes, records}
       end)}
    else
      {:error, :invalid_spool_limits}
    end
  end

  defp valid_quota?({name, bytes}, maxima) do
    case List.keyfind(maxima, name, 0) do
      {^name, maximum, _} -> is_integer(bytes) and bytes in 1..maximum
      _ -> false
    end
  end

  defp preflight_events(config, sources, [{"events", quota, _}]) when map_size(sources) == 0 do
    binding = %{
      "acquisition" => config["acquisition"],
      "profile" => "plx_spot_check",
      "generation" => "9223372036854775807",
      "connection" => String.duplicate("c", 96)
    }

    Enum.reduce_while(PLXPeripheral.new().records, :ok, fn raw, :ok ->
      event =
        PLXPeripheral.event(
          raw,
          String.duplicate("e", 96),
          0xFFFFFFFFFFFFFFFF,
          String.duplicate("r", 96),
          config,
          :fixed_fixture_utc
        )

      case Wire.encode("measurement", %{
             "binding" => binding,
             "operation_id" => String.duplicate("o", 96),
             "event" => event
           }) do
        {:ok, bytes} when byte_size(bytes) + 32 + 1_048_576 <= quota -> {:cont, :ok}
        _ -> {:halt, {:error, :profile_message_limit}}
      end
    end)
  end

  defp preflight_events(_, _, _), do: :ok

  defp start_monitor(config, sources, resources, hub) do
    if sources != %{} and config["preview"] == true do
      case Supervisor.start_child(
             resources,
             {Monitor,
              {Map.take(config, ~w(spool spool_owner trace_monitor trace_limit_bytes)),
               config["boot"], hub}}
           ) do
        {:ok, pid} ->
          pid

        {:error, reason} ->
          Diagnostics.warning("optional_monitor_start", reason)
          nil
      end
    end
  end

  defp session_report(config, outcome, spool) do
    Map.merge(Diagnostics.outcome(outcome), %{
      "acquisition" => config["acquisition"],
      "spool" => Map.new(spool, fn {name, pid} -> {name, Spool.stats(pid)} end)
    })
  end

  defp run_admitted(config, sources, spool, monitor, hub, state, socket, admission) do
    frozen = admission["phase"] in @frozen_phases
    if frozen, do: stop_capture(hub)

    inventory =
      if frozen and config["profile"] == "plx_spot_check",
        do: final_inventory(config["spool"]),
        else: {:ok, :unknown}

    with {:ok, known_inventory} <- inventory,
         {:ok, plan} <- admission_plan(config["profile"], admission["phase"], known_inventory) do
      case plan do
        {:finalize, fields} ->
          finalize_admitted(config, hub, state, socket, admission, fields)

        :capture ->
          capture_admitted(config, sources, spool, monitor, hub, state, socket, admission)
      end
    end
  end

  defp finalize_admitted(config, hub, state, socket, admission, fields) do
    # Frozen disclosure carries no source write authority. In particular,
    # a terminal-only host successor is not a receipt handoff for local ACK reclamation.
    with {:ok, %{"type" => "sealed", "digest" => digest}} <-
           await_finalization(
             socket,
             admission["binding"],
             fields,
             config["session_deadline"],
             hub
           ),
         {:ok, _} <-
           transition(state, {:sealed, digest}, System.monotonic_time(:millisecond)) do
      {:ok, digest}
    end
  end

  defp capture_admitted(config, sources, spool, monitor, hub, state, socket, admission) do
    if :ets.member(hub, :finalization_only),
      do: {:error, :phase_regression},
      else: run_capturing(config, sources, spool, monitor, hub, state, socket, admission)
  end

  defp run_capturing(config, sources, spool, monitor, hub, state, socket, admission) do
    deadline = min(admission["authority_deadline"], config["session_deadline"])

    :ets.insert(hub, [
      {:authority, admission["binding"], deadline},
      {:production_deadline, deadline}
    ])

    try do
      case config["profile"] do
        "paired_exam" ->
          paired(config, socket, spool, monitor, hub, sources, admission, state)

        "plx_spot_check" ->
          upload_events(config, socket, spool["events"], admission)
      end
    after
      :ets.delete(hub, :authority)
      invalidate_spools(spool, admission["binding"])
    end
  end

  defp admit_connected(config, sources, spool, monitor, hub, state, socket, deadline) do
    started = System.monotonic_time(:millisecond)

    with {:ok, reply} <-
           Transport.request_until(socket, "hello", hello(config, sources), deadline),
         {:ok, admission} <- validate_admission(reply, config, started),
         {:ok, state} <-
           transition(
             state,
             {:admitted, admission["binding"], admission["authority_deadline"],
              admission["phase"]},
             System.monotonic_time(:millisecond)
           ) do
      run_admitted(config, sources, spool, monitor, hub, state, socket, admission)
    end
  end

  defp connect_once(config, sources, spool, monitor, hub, state) do
    now = System.monotonic_time(:millisecond)
    deadline = min(now + @open_allowance, reconnect_deadline(hub, config["session_deadline"]))

    with {:ok, socket} <- Transport.connect(config, "control", deadline) do
      try do
        admit_connected(config, sources, spool, monitor, hub, state, socket, deadline)
      after
        Transport.close(socket)
      end
    end
  end

  defp control_observations(reply, config, socket, hub, admission, iteration) do
    if reply["stop_requested"] == true, do: :ets.insert(hub, {:stop, true})

    if rem(iteration + 1, 5) == 0 and admission["phase"] == "capturing" and
         config["resuming_source"] != true,
       do: record_clock_probes(config, socket, admission["binding"])
  end

  defp control_active(config, socket, monitor, hub, active, admission, iteration) do
    with :ok <- control_alive(hub),
         :ok <- submit_monitor_results(socket, admission["binding"], 1),
         {:ok, reply, authority} <- poll(socket, admission, config, hub),
         :ok <- monitor_response(reply, authority, monitor, hub) do
      control_observations(reply, config, socket, hub, admission, iteration)

      Process.sleep(100)
      control(config, socket, monitor, hub, active, admission, iteration + 1)
    end
  end

  defp transmit_monitor_frame(socket, binding, control_binding, hub, at, bytes, index, now) do
    Process.sleep(max(0, at + index * 20 - now))

    with :ok <- current_control(hub, control_binding),
         :ok <- Transport.send_frame(socket, {:binary, bytes}),
         {:ok, %{"type" => "monitor_credit", "binding" => ^binding}} <-
           Transport.recv(socket) do
      {:cont, :ok}
    else
      _ -> {:halt, :failed}
    end
  end

  defp send_monitor_frame(socket, binding, control_binding, hub, at, bytes, index) do
    now = System.monotonic_time(:millisecond)

    if now - at <= 200 do
      transmit_monitor_frame(socket, binding, control_binding, hub, at, bytes, index, now)
    else
      {:cont, :ok}
    end
  end

  defp send_latest_batch(socket, binding, control_binding, hub, batch_id, at, frames) do
    result =
      Enum.reduce_while(Enum.with_index(frames), :ok, fn {bytes, index}, _ ->
        send_monitor_frame(socket, binding, control_binding, hub, at, bytes, index)
      end)

    if result == :ok,
      do: send_latest(socket, binding, control_binding, hub, batch_id),
      else: :ok
  end

  defp collect_event(config, spool, raw, sequence, prior) do
    case Spool.get(spool, "events", sequence) do
      {:ok, bytes} ->
        JSON.decode!(bytes)

      :absent ->
        event =
          PLXPeripheral.event(
            raw,
            Transport.operation_id(),
            sequence,
            prior,
            config,
            :fixed_fixture_utc
          )

        :ok = Spool.put(spool, "events", sequence, MedEx.CanonicalJSON.encode(event))
        event
    end
  end
end

defmodule MedFabric.Handheld.CLI do
  @moduledoc "Run a configured synthetic/reference paired or PLX acquisition."
  alias MedFabric.Handheld.{Diagnostics, Session, Tasks}

  def main(args) do
    case invocation(args) do
      {:ok, config, profile} ->
        task = Task.Supervisor.async_nolink(Tasks, fn -> Session.run(config, profile) end)

        case Task.yield(task, :infinity) do
          {:ok, %{"status" => "complete"}} -> IO.puts("Synthetic acquisition sealed")
          {:ok, report} -> fail(Diagnostics.exit_status(report))
          {:exit, reason} -> fail(Diagnostics.exit_status(reason))
        end

      {:error, :invalid_configuration} ->
        fail(78)
    end
  end

  defp invocation(args) do
    with {options, [], []} <-
           OptionParser.parse(Enum.reject(args, &(&1 == "--")),
             strict: [config: :string, scenario: :string]
           ),
         path when is_binary(path) <- options[:config],
         profile when profile in ~w(paired_exam plx_spot_check) <- options[:scenario],
         {:ok, bytes, _} <- MedEx.Storage.File.read_bounded_regular_file(path, 65_536),
         {:ok, config} when is_map(config) <- JSON.decode(bytes) do
      {:ok, config, profile}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  @spec fail(non_neg_integer()) :: no_return()
  defp fail(status) do
    IO.puts(:stderr, "Acquisition stopped; retained source requires reconciliation")
    Logger.flush()
    System.halt(status)
  end
end
