Postgrex.Types.define(MedFabric.Store.Postgres.Types, [], json: MedFabric.Store.JSON)

defmodule MedFabric.Store.Postgres do
  @moduledoc "Native PostgreSQL connection and schema setup."

  @enforce_keys [:pool, :lane]
  defstruct @enforce_keys ++ [durability_policy: %{commit: :local_durable, schema: "public"}]

  @lanes [:ordinary, :urgent, :effects, :offline, :bootstrap]
  @safe_modes ~w(local remote_write on remote_apply)
  @settings """
  SELECT current_setting('fsync'), current_setting('full_page_writes'),
         current_setting('synchronous_commit'), pg_is_in_recovery(),
         current_setting('transaction_read_only'), current_schema(), current_database()
  """
  @write_setup """
  SELECT set_config('lock_timeout',$1,true), current_setting('fsync'),
         current_setting('full_page_writes'), current_setting('synchronous_commit'),
         pg_is_in_recovery(), current_setting('transaction_read_only'),
         current_schema(), current_database()
  """

  def pool(%__MODULE__{pool: pool, lane: lane}) when lane in @lanes, do: pool
  def pool(%DBConnection{} = tx), do: tx

  @doc "Explicit bootstrap/test handle; never used as an implicit runtime fallback."
  def bootstrap(pool, schema \\ "public") do
    %__MODULE__{
      pool: pool,
      lane: :bootstrap,
      durability_policy: %{commit: :local_durable, schema: schema}
    }
  end

  def write(db, fun, opts \\ []), do: transact(db, :write, fun, opts)
  def read(db, fun, opts \\ []), do: transact(db, :read, fun, opts)

  defp transact(%__MODULE__{lane: lane} = db, mode, fun, opts) when lane in @lanes do
    ref = make_ref()
    options = transaction_options(lane, opts)
    cutoff = System.monotonic_time(:millisecond) + options[:timeout]
    admission = opts[:admission] == true and not options[:queue]
    options = Keyword.merge(options, deadline: cutoff, log: &record_transaction(ref, &1))
    options = if admission, do: Keyword.put(options, :checkout_retries, 0), else: options
    Process.put(ref, {:before_callback, :unconfirmed})

    try do
      db.pool
      |> Postgrex.transaction(&run_transaction(&1, db, mode, ref, fun, cutoff), options)
      |> normalize_transaction(Process.get(ref), admission)
    rescue
      _ in [DBConnection.ConnectionError, Postgrex.Error] ->
        transaction_failure(Process.get(ref), admission)
    catch
      :exit, {_, {module, _, _}} when module in [DBConnection, DBConnection.Holder, GenServer] ->
        transaction_failure(Process.get(ref), admission)
    after
      Process.delete(ref)
    end
  end

  # Nested DBConnection transactions share the outer transaction, not a
  # separate savepoint/commit. These fixture/bootstrap results are provisional;
  # the enclosing owner alone classifies the wire transaction outcome.
  defp transact(%DBConnection{} = tx, _mode, fun, _opts) do
    tx |> Postgrex.transaction(fun) |> normalize(:entered)
  end

  defp transaction_options(lane, opts) do
    timeout = if lane in [:effects, :offline, :bootstrap], do: 40_000, else: 2_000

    # Queueing is not an application authority. Bootstrap can wait only within its explicit budget.
    [
      timeout: Keyword.get(opts, :timeout, timeout),
      queue: lane == :bootstrap and opts[:queue] == true
    ]
  end

  defp run_transaction(tx, db, mode, ref, fun, cutoff) do
    require_callback_budget!(tx, cutoff)
    setup_transaction!(tx, mode, db.durability_policy, cutoff)
    require_callback_budget!(tx, cutoff)
    Process.put(ref, {:entered, :unconfirmed})
    result = invoke_transaction_callback(tx, fun)
    require_callback_budget!(tx, cutoff)
    result
  end

  defp require_callback_budget!(tx, cutoff) do
    if System.monotonic_time(:millisecond) >= cutoff,
      do: Postgrex.rollback(tx, :admission_expired)
  end

  defp setup_transaction!(tx, :write, policy, cutoff) do
    lock = lock_setting(cutoff)

    case Postgrex.query!(tx, @write_setup, [lock], timeout: remaining_budget(cutoff)).rows do
      [[^lock | settings]] ->
        unless safe_settings?(settings, policy),
          do: Postgrex.rollback(tx, :durability_policy_violation)

      _ ->
        Postgrex.rollback(tx, :durability_policy_violation)
    end
  end

  defp setup_transaction!(tx, :read, _policy, cutoff) do
    Postgrex.query!(tx, "SET TRANSACTION READ ONLY", [], timeout: remaining_budget(cutoff))
    require_callback_budget!(tx, cutoff)

    Postgrex.query!(tx, "SELECT set_config('lock_timeout',$1,true)", [lock_setting(cutoff)],
      timeout: remaining_budget(cutoff)
    )
  end

  defp remaining_budget(cutoff), do: max(1, cutoff - System.monotonic_time(:millisecond))
  defp lock_setting(cutoff), do: Integer.to_string(min(750, remaining_budget(cutoff))) <> "ms"

  defp invoke_transaction_callback(tx, fun) do
    fun.(tx)
  rescue
    error in Postgrex.Error ->
      state = error.postgres && error.postgres[:pg_code]
      # Wire-level connection exceptions and operator/crash shutdown may
      # arrive after submission. They do not establish a rolled-back transaction.
      if confirmed_sql_error?(state) do
        Postgrex.rollback(tx, {:sql_rollback, rollback_kind(state), state})
      else
        reraise error, __STACKTRACE__
      end
  end

  defp confirmed_sql_error?(state) when is_binary(state) do
    not String.starts_with?(state, "08") and state not in ["57P01", "57P02", "57P03"]
  end

  defp confirmed_sql_error?(_), do: false

  # DBConnection 2.10.3 logs the native terminal operation synchronously in
  # this caller, but can return the application rollback reason even when
  # ROLLBACK failed. Postgrex 0.23.0 emits these command tags after ReadyForQuery.
  # Record only the disposition of this exact invocation, never SQL/parameters.
  defp record_transaction(ref, entry) do
    {phase, _} = Process.get(ref)
    Process.put(ref, {phase, transaction_disposition(entry)})
  end

  defp transaction_disposition(%DBConnection.LogEntry{
         call: :rollback,
         result: {:ok, %Postgrex.Result{command: :rollback}}
       }),
       do: :rolled_back

  defp transaction_disposition(%DBConnection.LogEntry{
         call: :commit,
         result: {:ok, %Postgrex.Result{command: :commit}}
       }),
       do: :committed

  # The pinned default ConnectionPool sends this exact refusal without
  # transferring a holder. No checkout retries are permitted for admission.
  defp transaction_disposition(%DBConnection.LogEntry{
         call: :begin,
         query: :begin,
         pool_time: time,
         connection_time: nil,
         idle_time: nil,
         result:
           {:error,
            %DBConnection.ConnectionError{
              message: "connection not available and queuing is disabled"
            }}
       })
       when is_integer(time),
       do: :checkout_refused

  defp transaction_disposition(%DBConnection.LogEntry{call: call})
       when call in [:commit, :rollback],
       do: :terminal_unconfirmed

  defp transaction_disposition(_), do: :unconfirmed

  defp normalize_transaction({:ok, _} = outcome, {:entered, :committed}, _), do: outcome
  defp normalize_transaction({:ok, _}, _, _), do: {:error, :commit_unknown}

  # A detected policy violation remains a stop condition, regardless of cleanup.
  defp normalize_transaction({:error, :durability_policy_violation} = outcome, _, _), do: outcome

  defp normalize_transaction({:error, _} = outcome, {phase, :rolled_back}, _),
    do: normalize(outcome, phase)

  defp normalize_transaction({:error, _}, state, admission),
    do: transaction_failure(state, admission)

  defp transaction_failure({:before_callback, :checkout_refused}, true),
    do: {:error, {:not_submitted, :checkout_refused}}

  defp transaction_failure({_, :terminal_unconfirmed}, _), do: {:error, :commit_unknown}
  defp transaction_failure({phase, _}, _), do: failure_at(phase)

  defp normalize({:ok, value}, _), do: {:ok, value}

  defp normalize({:error, :durability_policy_violation}, _),
    do: {:error, :durability_policy_violation}

  defp normalize({:error, {:sql_rollback, kind, state}}, _),
    do: {:error, {:rollback, kind, state}}

  defp normalize({:error, %DBConnection.ConnectionError{}}, phase), do: failure_at(phase)
  defp normalize({:error, %Postgrex.Error{}}, phase), do: failure_at(phase)

  defp normalize({:error, {:domain_rejected, reason}}, :entered),
    do: {:error, {:rejected, reason}}

  defp normalize({:error, _}, phase), do: failure_at(phase)
  defp failure_at(:before_callback), do: {:error, {:not_submitted, :unavailable}}
  defp failure_at(_), do: {:error, :commit_unknown}

  @doc false
  def rollback_kind(code) when code in ["55P03", "40001", "40P01"], do: :contention

  def rollback_kind(code) when code in ["23505", "23514", "23503", "23502", "23P01"],
    do: :constraint

  def rollback_kind("57014"), do: :cancelled
  def rollback_kind(_), do: :database_error

  @doc false
  def safe_settings?(["on", "on", commit, false, "off", schema, database], policy) do
    policy[:commit] == :local_durable and commit in @safe_modes and
      is_binary(schema) and schema == policy[:schema] and
      (is_nil(policy[:database]) or database == policy[:database])
  end

  def safe_settings?(_, _), do: false

  defp verify_connection!(conn, policy) do
    case Postgrex.query!(conn, @settings, []).rows do
      [settings] ->
        unless safe_settings?(settings, policy), do: raise("durability_policy_violation")

      _ ->
        raise("durability_policy_violation")
    end

    :ok
  end

  @doc "Transaction-free responsiveness probe on the effect pool within the original cutoff."
  def effect_probe(db, cutoff) do
    remaining = cutoff - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :admission_expired}
    else
      options = [queue: false, timeout: min(remaining, 2_000)]

      check_effect_connection(Postgrex.query(pool(db), "SELECT 1", [], options), cutoff)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :backend_unavailable}
  catch
    :exit, _ -> {:error, :backend_unavailable}
  end

  defp check_effect_connection({:ok, %{rows: [[1]]}}, cutoff) do
    if System.monotonic_time(:millisecond) < cutoff, do: :ok, else: {:error, :admission_expired}
  end

  defp check_effect_connection(_, _cutoff), do: {:error, :backend_unavailable}

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  def start_link(opts) do
    {url, opts} = Keyword.pop!(opts, :url)
    {ready_timeout, opts} = Keyword.pop(opts, :ready_timeout, 5_000)
    uri = parse_postgres_url!(url)
    database = URI.decode(String.trim_leading(uri.path, "/"))
    policy = connection_policy(database, opts)
    opts = attach_after_connect!(opts, policy)
    connection = Enum.map(URI.decode_query(uri.query || ""), &connection_option/1)
    location = if connection[:socket_dir], do: [], else: [hostname: uri.host || "localhost"]

    with {:ok, pid} <-
           Postgrex.start_link(
             [
               database: database,
               port: uri.port || 5432,
               types: MedFabric.Store.Postgres.Types
             ] ++
               location ++ credentials(uri.userinfo) ++ connection ++ opts
           ) do
      await_ready(pid, Keyword.get(opts, :pool_size, 1), ready_timeout)
    end
  end

  defp parse_postgres_url!(url) do
    uri = URI.new!(url)

    unless uri.scheme in ["postgres", "postgresql"] and is_binary(uri.path) and
             byte_size(uri.path) > 1,
           do: raise(ArgumentError, "Expected a PostgreSQL database URL")

    uri
  end

  defp connection_policy(database, opts) do
    schema = Keyword.get(opts[:parameters] || [], :search_path, "public")
    %{commit: :local_durable, schema: schema, database: database}
  end

  defp attach_after_connect!(opts, policy) do
    if Keyword.has_key?(opts, :after_connect),
      do: raise(ArgumentError, "custom after_connect is not supported")

    Keyword.put(opts, :after_connect, fn conn -> verify_connection!(conn, policy) end)
  end

  # Hold every startup checkout concurrently. A SELECT on just one connection
  # cannot establish that the other configured lanes completed after_connect.
  # This is startup-only, no application DML and no persistent checkout owner.
  defp await_ready(pid, size, timeout) do
    owner = :erlang.alias()
    tag = make_ref()
    deadline = System.monotonic_time(:millisecond) + timeout

    workers =
      for _ <- 1..size do
        spawn_monitor(fn -> readiness_checkout(pid, owner, tag, deadline) end)
      end

    result = collect_ready(workers, tag, deadline, %{})
    Enum.each(workers, fn {worker, _} -> send(worker, {tag, :release}) end)
    retirement = collect_ready_retirement(workers, tag, deadline)
    :erlang.unalias(owner)
    drain_readiness(tag)

    case {result, retirement} do
      {:ok, :ok} -> {:ok, pid}
      _ -> stop_unready(pid, :database_pool_not_ready)
    end
  end

  defp readiness_checkout(pid, owner, tag, deadline) do
    result =
      Postgrex.transaction(
        pid,
        fn tx ->
          [[backend]] = Postgrex.query!(tx, "SELECT pg_backend_pid()", []).rows
          send(owner, {tag, :checked_out, self(), backend})

          receive do
            {^tag, :release} -> :ok
          after
            max(0, deadline - System.monotonic_time(:millisecond)) ->
              Postgrex.rollback(tx, :startup_deadline)
          end
        end,
        timeout: max(1, deadline - System.monotonic_time(:millisecond)),
        queue: true
      )

    send(owner, {tag, :finished, self(), result == {:ok, :ok}})
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      send(owner, {tag, :finished, self(), false})
  catch
    :exit, _ -> send(owner, {tag, :finished, self(), false})
  end

  defp collect_ready([], _, _, _), do: :ok

  defp collect_ready(pending, tag, deadline, backends) do
    receive do
      {^tag, :checked_out, worker, backend} ->
        if List.keymember?(pending, worker, 0) and not Map.has_key?(backends, backend) do
          collect_ready(
            List.keydelete(pending, worker, 0),
            tag,
            deadline,
            Map.put(backends, backend, true)
          )
        else
          :error
        end
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> :error
    end
  end

  defp collect_ready_retirement(workers, tag, deadline) do
    # A worker can finish only after its transaction has returned. Drain its
    # monitor too; never report a ready pool while a startup checkout is held.
    result =
      Enum.reduce(workers, :ok, fn {worker, ref}, acc ->
        finished =
          receive do
            {^tag, :finished, ^worker, true} -> :ok
            {^tag, :finished, ^worker, false} -> :error
          after
            max(0, deadline - System.monotonic_time(:millisecond)) -> :error
          end

        retired =
          receive do
            {:DOWN, ^ref, :process, ^worker, :normal} -> :ok
            {:DOWN, ^ref, :process, ^worker, _} -> :error
          after
            max(0, deadline - System.monotonic_time(:millisecond)) -> :error
          end

        if retired != :ok do
          Process.exit(worker, :kill)
          Process.demonitor(ref, [:flush])
        end

        if acc == :ok and finished == :ok and retired == :ok, do: :ok, else: :error
      end)

    result
  end

  defp drain_readiness(tag) do
    receive do
      {^tag, :checked_out, _, _} -> drain_readiness(tag)
      {^tag, :finished, _, _} -> drain_readiness(tag)
    after
      0 -> :ok
    end
  end

  defp stop_unready(pid, reason) do
    ref = Process.monitor(pid)
    Process.unlink(pid)

    try do
      GenServer.stop(pid, :normal, 1_000)
    catch
      :exit, _ -> Process.exit(pid, :kill)
    end

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> {:error, reason}
    after
      1_000 ->
        Process.demonitor(ref, [:flush])
        {:error, :database_startup_cleanup_unknown}
    end
  end

  defp credentials(nil), do: []

  defp credentials(info) do
    case String.split(info, ":", parts: 2) do
      [user] -> [username: URI.decode(user)]
      [user, pw] -> [username: URI.decode(user), password: URI.decode(pw)]
    end
  end

  defp connection_option({"host", "/" <> _ = path}), do: {:socket_dir, path}
  defp connection_option({"sslmode", "disable"}), do: {:ssl, false}

  defp connection_option({"sslmode", "verify-full"}),
    do: {:ssl, [verify: :verify_peer, cacerts: :public_key.cacerts_get()]}

  defp connection_option({key, _}),
    do: raise(ArgumentError, "Unsupported PostgreSQL URL option #{key}")

  @tables ~w(deployment_identity encounters browser_sessions encounter_exports device_credentials device_grants acquisitions browser_creations acquisition_sessions stream_attempts acquisition_facts measurement_events device_commands acquisition_frozen_inputs acquisition_manifests manual_evidence reviews observations outbox_deliveries delivery_attempts)

  def migrate(db, deployment_uuid) do
    app = Application.get_application(__MODULE__) || :mf_store
    path = Application.app_dir(app, "priv/sql/001_schema_v3.sql")

    with true <-
           is_binary(deployment_uuid) and
             Regex.match?(
               ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
               deployment_uuid
             ),
         {:ok, bytes, _} <- MedEx.Storage.File.read_bounded_regular_file(path, 65_536) do
      checksum = MedEx.Serialization.sha256(bytes)

      write(
        db,
        fn tx ->
          # Schema identity already scopes every migration/catalog query. Use
          # its OID in this lock too, so independent schemas cannot starve each
          # other's bounded bootstrap. The high word reserves our lock family.
          query(
            tx,
            "SELECT pg_advisory_xact_lock((73160649::bigint << 32) | oid::bigint) FROM pg_catalog.pg_namespace WHERE nspname=current_schema()",
            []
          )

          tables =
            query(
              tx,
              "SELECT tablename FROM pg_tables WHERE schemaname=current_schema() ORDER BY tablename",
              []
            )
            |> List.flatten()

          migrate_tables!(tx, tables, bytes, deployment_uuid, checksum)

          :ok
        end,
        queue: true
      )
    else
      _ -> {:error, :schema_resource_or_identity_missing}
    end
  end

  defp migrate_tables!(tx, tables, bytes, deployment_uuid, checksum) do
    cond do
      tables == [] ->
        bytes
        |> String.split("-- statement")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.each(&query(tx, &1, []))

        fingerprint = schema_fingerprint(tx)

        query(
          tx,
          "INSERT INTO deployment_identity(singleton,deployment_uuid,revision,migration_sha256,schema_fingerprint) VALUES(true,$1::text::uuid,3,$2,$3)",
          [deployment_uuid, checksum, fingerprint]
        )

      Enum.sort(tables) == Enum.sort(@tables) ->
        verify_deployment!(tx, deployment_uuid, checksum)

      true ->
        Postgrex.rollback(tx, {:domain_rejected, :incompatible_schema})
    end
  end

  defp verify_deployment!(tx, deployment_uuid, checksum) do
    case query(
           tx,
           "SELECT deployment_uuid::text,revision,migration_sha256,schema_fingerprint FROM deployment_identity WHERE singleton",
           []
         ) do
      [[^deployment_uuid, 3, ^checksum, fingerprint]] ->
        unless fingerprint == schema_fingerprint(tx),
          do: Postgrex.rollback(tx, {:domain_rejected, :schema_drift})

      _ ->
        Postgrex.rollback(tx, {:domain_rejected, :incompatible_deployment})
    end
  end

  @doc "Verify the installed authority schema without creating or migrating anything."
  def verify_existing(db, deployment_uuid) do
    app = Application.get_application(__MODULE__) || :mf_store
    path = Application.app_dir(app, "priv/sql/001_schema_v3.sql")

    with {:ok, bytes, _} <- MedEx.Storage.File.read_bounded_regular_file(path, 65_536) do
      checksum = MedEx.Serialization.sha256(bytes)

      read(db, fn tx ->
        verify_deployment!(tx, deployment_uuid, checksum)
        :ok
      end)
    end
  end

  def identity(db) do
    case read(db, fn tx ->
           query(
             tx,
             "SELECT deployment_uuid::text,revision,recovery_state FROM deployment_identity WHERE singleton",
             []
           )
         end) do
      {:ok, [[uuid, 3, state]]} ->
        {:ok, %{deployment_uuid: uuid, revision: 3, recovery_state: state}}

      _ ->
        {:error, :incompatible_deployment}
    end
  end

  def backend_id(tx), do: query(tx, "SELECT pg_backend_pid()", []) |> hd() |> hd()

  defp schema_fingerprint(tx) do
    relations =
      query(
        tx,
        "SELECT c.relname,c.relkind::text,c.relpersistence::text FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=current_schema() AND c.relkind IN ('r','p','f') ORDER BY c.relname",
        []
      )

    unless relations == Enum.map(Enum.sort(@tables), &[&1, "r", "p"]),
      do: Postgrex.rollback(tx, {:domain_rejected, :nonpermanent_authority_relation})

    columns =
      query(
        tx,
        "SELECT table_name,column_name,data_type,is_nullable,column_default FROM information_schema.columns WHERE table_schema=current_schema() ORDER BY table_name,ordinal_position",
        []
      )

    constraints =
      query(
        tx,
        "SELECT c.relname,k.conname,pg_get_constraintdef(k.oid) FROM pg_constraint k JOIN pg_class c ON c.oid=k.conrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=current_schema() ORDER BY c.relname,k.conname",
        []
      )

    triggers =
      query(
        tx,
        "SELECT c.relname,t.tgname,pg_get_triggerdef(t.oid) FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=current_schema() AND NOT t.tgisinternal ORDER BY c.relname,t.tgname",
        []
      )

    indexes =
      query(
        tx,
        "SELECT tablename,indexname,indexdef FROM pg_indexes WHERE schemaname=current_schema() ORDER BY tablename,indexname",
        []
      )

    functions =
      query(
        tx,
        "SELECT p.proname,pg_get_functiondef(p.oid) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname=current_schema() AND p.prokind='f' ORDER BY p.proname,p.oid",
        []
      )

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({relations, columns, constraints, triggers, indexes, functions}, [
        :deterministic
      ])
    )
    |> Base.encode16(case: :lower)
  end

  defp query(tx, sql, args),
    do: Postgrex.query!(pool(tx), sql, args, queue: false, timeout: 2_000).rows
end
