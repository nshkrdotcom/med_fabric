Postgrex.Types.define(MedFabric.Store.Postgres.Types, [], json: MedFabric.Store.JSON)

defmodule MedFabric.Store.Postgres do
  @moduledoc "Native PostgreSQL connection and schema setup."

  @enforce_keys [:pool, :lane]
  defstruct @enforce_keys ++ [admission: nil]

  def pool(%__MODULE__{pool: pool}), do: pool
  def pool(db), do: db

  @doc "Bounded checkout. Control acquisition permits precede checkout and remain poisoned on uncertain cleanup."
  def transaction(db, fun, opts \\ []) do
    {ids, opts} = Keyword.pop(opts, :acquisition_ids, [])
    {class, opts} = Keyword.pop(opts, :control_class, :ordinary)
    timeout = if match?(%__MODULE__{lane: :effect}, db), do: 40_000, else: 2_000
    options = Keyword.merge([timeout: timeout, queue: false], opts)

    case permit(db, Enum.sort(Enum.uniq(ids)), class) do
      {:ok, permit} ->
        result =
          Postgrex.transaction(
            pool(db),
            fn tx ->
              Postgrex.query!(tx, "SET LOCAL lock_timeout = '750ms'", [])

              try do
                fun.(tx)
              rescue
                error in Postgrex.Error ->
                  Postgrex.rollback(tx, {:database_busy, error.postgres[:code]})
              end
            end,
            options
          )

        # A normal return proves rollback/commit and pool check-in completed.
        release_permit(db, permit)
        result

      error ->
        error
    end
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

  defp permit(%__MODULE__{lane: :control, admission: {acquire, release}}, ids, class)
       when is_function(acquire, 2) and is_function(release, 1), do: acquire.(ids, class)

  defp permit(%__MODULE__{lane: :control}, _, _),
    do: {:error, :control_admission_required}

  defp permit(_, _, _), do: {:ok, nil}

  defp release_permit(%__MODULE__{lane: :control, admission: {_, release}}, token),
    do: release.(token)

  defp release_permit(_, nil), do: :ok

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  def start_link(opts) do
    {url, opts} = Keyword.pop!(opts, :url)
    {ready_timeout, opts} = Keyword.pop(opts, :ready_timeout, 5_000)
    uri = URI.new!(url)

    unless uri.scheme in ["postgres", "postgresql"] and is_binary(uri.path) and
             byte_size(uri.path) > 1,
           do: raise(ArgumentError, "Expected a PostgreSQL database URL")

    auth = credentials(uri.userinfo)
    connection = Enum.map(URI.decode_query(uri.query || ""), &connection_option/1)
    location = if connection[:socket_dir], do: [], else: [hostname: uri.host || "localhost"]

    with {:ok, pid} <-
           Postgrex.start_link(
             [
               database: URI.decode(String.trim_leading(uri.path, "/")),
               port: uri.port || 5432,
               types: MedFabric.Store.Postgres.Types
             ] ++
               location ++ auth ++ connection ++ opts
           ) do
      await_ready(pid, ready_timeout)
    end
  end

  defp await_ready(pid, timeout) do
    case Postgrex.query(pid, "SELECT 1", [], timeout: timeout) do
      {:ok, %{rows: [[1]]}} ->
        {:ok, pid}

      {:error, reason} ->
        stop_unready(pid, reason)
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> stop_unready(pid, error)
  catch
    :exit, reason -> stop_unready(pid, reason)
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
         {:ok, bytes} <- File.read(path) do
      checksum = MedEx.Serialization.sha256(bytes)

      transaction(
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
        Postgrex.rollback(tx, :incompatible_schema)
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
          do: Postgrex.rollback(tx, :schema_drift)

      _ ->
        Postgrex.rollback(tx, :incompatible_deployment)
    end
  end

  def identity(db) do
    case query(
           db,
           "SELECT deployment_uuid::text,revision,recovery_state FROM deployment_identity WHERE singleton",
           []
         ) do
      [[uuid, 3, state]] -> {:ok, %{deployment_uuid: uuid, revision: 3, recovery_state: state}}
      _ -> {:error, :incompatible_deployment}
    end
  end

  def backend_id(tx), do: query(tx, "SELECT pg_backend_pid()", []) |> hd() |> hd()

  defp schema_fingerprint(tx) do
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
      :erlang.term_to_binary({columns, constraints, triggers, indexes, functions}, [
        :deterministic
      ])
    )
    |> Base.encode16(case: :lower)
  end

  defp query(tx, sql, args),
    do: Postgrex.query!(pool(tx), sql, args, queue: false, timeout: 2_000).rows
end
