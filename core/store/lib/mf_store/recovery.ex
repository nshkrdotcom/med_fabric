defmodule MedFabric.Store.Recovery do
  @moduledoc """
  Checksummed current-revision recovery inventory. Missing later native facts never become an
  operator-approved absence.
  """
  alias MedEx.{CanonicalJSON, Receipt, Serialization}
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.Postgres
  @maximum_inventory 268_435_456
  @catalog_tables ~w(deployment_identity encounters browser_sessions encounter_exports device_credentials device_grants acquisitions browser_creations acquisition_sessions stream_attempts acquisition_facts measurement_events device_commands acquisition_frozen_inputs acquisition_manifests manual_evidence reviews observations outbox_deliveries delivery_attempts)

  def block(db, cut_point) when is_binary(cut_point) do
    if lsn?(cut_point) do
      S.write(db, fn tx ->
        S.rows(tx, "SELECT singleton FROM deployment_identity WHERE singleton FOR UPDATE", [])

        S.rows(
          tx,
          "UPDATE deployment_identity SET " <>
            "recovery_state='blocked',restored_cut_point=$1,reconciliation_digest=NULL WHERE " <>
            "singleton",
          [cut_point]
        )

        :ok
      end)
    else
      {:error, :invalid_cut_point}
    end
  end

  @doc """
  Capture the complete quiesced authority catalog to preserve with a current DB/WAL backup;
  never a claim that an older backup is current.
  """
  def inventory(db) do
    S.write(db, fn tx ->
      [[uuid, revision, migration, state]] =
        S.rows(
          tx,
          "SELECT deployment_uuid::text,revision,migration_sha256,recovery_state FROM " <>
            "deployment_identity WHERE singleton FOR UPDATE",
          []
        )

      unless state == "blocked", do: S.abort(tx, :admissions_must_be_blocked)
      require_quiesced!(tx)
      [[lsn]] = S.rows(tx, "SELECT pg_current_wal_lsn()::text", [])

      value = %{
        "schema" => "medfabric.recovery-inventory.v3",
        "scope" => "whole_deployment",
        "deployment_uuid" => uuid,
        "revision" => to_string(revision),
        "migration_sha256" => migration,
        "cut_point" => lsn,
        "catalog" => catalog(tx)
      }

      bytes = CanonicalJSON.encode(value)
      if byte_size(bytes) > @maximum_inventory, do: S.abort(tx, :inventory_capacity)
      %{bytes: bytes, digest: Serialization.sha256(bytes), cut_point: lsn}
    end)
  end

  def inspect_inventory(bytes, digest)
      when is_binary(bytes) and byte_size(bytes) <= @maximum_inventory do
    with true <- Serialization.sha256(bytes) == digest,
         {:ok,
          %{
            "schema" => "medfabric.recovery-inventory.v3",
            "scope" => "whole_deployment",
            "revision" => "3"
          } = value} <-
           CanonicalJSON.decode(bytes, CanonicalJSON.limits(@maximum_inventory, 64_000_000)),
         true <-
           Enum.sort(Map.keys(value)) ==
             ~w(catalog cut_point deployment_uuid migration_sha256 revision schema scope),
         true <- CanonicalJSON.encode(value) == bytes and lsn?(value["cut_point"]) do
      {:ok, value}
    else
      _ -> {:error, :invalid_authority_inventory}
    end
  end

  def inspect_inventory(_, _), do: {:error, :invalid_authority_inventory}

  @doc """
  Read the explicit artifact identities needed by the host to obtain actual recovery proofs
  while admissions remain blocked.
  """
  def artifact_catalog(db, mode \\ :blocked) do
    S.write(db, fn tx ->
      require_catalog_mode!(tx, mode)

      bounded_catalog!(tx)

      acquisitions =
        for [id, artifact_key, descriptors, state] <-
              S.rows(
                tx,
                "SELECT a.id,a.artifact_key,COALESCE(s.descriptors,'{}'::jsonb),a.state FROM acquisitions a " <>
                  "LEFT JOIN acquisition_sessions s USING(id) ORDER BY a.id",
                []
              ),
            do: catalog_acquisition!(tx, id, artifact_key, descriptors, state)

      attempts =
        for [id, stream, fence, receipt, digest, descriptor, state, index] <-
              S.rows(
                tx,
                "SELECT " <>
                  "a.acquisition_id,a.stream,a.fence,a.receipt,a.index_digest," <>
                  "s.descriptors->a.stream,a.attempt_state,a.sealed_index FROM " <>
                  "stream_attempts " <>
                  "a JOIN acquisition_sessions s ON s.id=a.acquisition_id ORDER BY " <>
                  "a.acquisition_id,a.stream,a.generation",
                []
              ),
            do: %{
              acquisition: id,
              stream: stream,
              fence: fence,
              receipt: receipt,
              index_digest: digest,
              index: index,
              descriptor: descriptor,
              state: state
            }

      manifests =
        for [id, digest, body] <-
              S.rows(
                tx,
                "SELECT acquisition_id,digest,body FROM acquisition_manifests ORDER BY " <>
                  "acquisition_id",
                []
              ),
            do: %{acquisition: id, digest: digest, body: body}

      frozen =
        for [id, freeze_id, digest, bytes] <-
              S.rows(
                tx,
                "SELECT acquisition_id,freeze_id,digest,bytes FROM acquisition_frozen_inputs " <>
                  "ORDER BY acquisition_id",
                []
              ),
            do: %{acquisition: id, freeze_id: freeze_id, digest: digest, bytes: bytes}

      %{acquisitions: acquisitions, attempts: attempts, manifests: manifests, frozen: frozen}
    end)
  end

  @doc "Exact current SQL pin recheck immediately before abandoned preparation removal."
  def reclamation_candidate(db, %{acquisition: id, stream: stream, fence: fence}) do
    S.write(db, fn tx ->
      S.writable!(tx)

      S.rows(
        tx,
        """
        SELECT a.fence FROM stream_attempts a
        WHERE a.acquisition_id=$1 AND a.stream=$2 AND a.fence=$3
          AND a.attempt_state='quiescent' AND a.receipt IS NULL
          AND a.index_digest IS NULL AND a.sealed_index IS NULL
          AND NOT EXISTS(SELECT 1 FROM acquisition_frozen_inputs f WHERE f.acquisition_id=a.acquisition_id)
          AND NOT EXISTS(SELECT 1 FROM acquisition_manifests m WHERE m.acquisition_id=a.acquisition_id)
        """,
        [id, stream, fence]
      ) == [[fence]]
    end)
  end

  @doc "One bounded acquisition at a time, ordered by the immutable artifact key."
  def artifact_catalog_page(db, mode, after_key)
      when mode in [:startup, :maintenance, :blocked] and is_binary(after_key) do
    S.write(db, fn tx ->
      require_catalog_mode!(tx, mode)

      case S.rows(
             tx,
             """
             SELECT a.id,a.artifact_key,COALESCE(s.descriptors,'{}'::jsonb),a.state
             FROM acquisitions a LEFT JOIN acquisition_sessions s USING(id)
             WHERE a.artifact_key > $1 ORDER BY a.artifact_key LIMIT 1
             """,
             [after_key]
           ) do
        [] ->
          :end

        [[id, key, descriptors, state]] ->
          artifact_page(tx, id, key, descriptors, state)
      end
    end)
  end

  defp artifact_page(tx, id, key, descriptors, state) do
    acquisition = catalog_acquisition!(tx, id, key, descriptors, state)

    # Check the acquisition-local allocation before decoding retained objects.
    # Do not charge unrelated historical tables to the startup page.
    [[count, bytes]] =
      S.rows(
        tx,
        """
        SELECT count(*),COALESCE(sum(octet_length(row_to_json(a)::text)),0)::bigint
        FROM stream_attempts a WHERE acquisition_id=$1
        """,
        [id]
      )

    unless bytes + count * 1024 <= @maximum_inventory,
      do: S.abort(tx, :artifact_page_capacity)

    attempts =
      for [stream, fence, receipt, digest, descriptor, state, index] <-
            S.rows(
              tx,
              """
              SELECT a.stream,a.fence,a.receipt,a.index_digest,s.descriptors->a.stream,
                     a.attempt_state,a.sealed_index
              FROM stream_attempts a JOIN acquisition_sessions s ON s.id=a.acquisition_id
              WHERE a.acquisition_id=$1 ORDER BY a.stream,a.generation,a.number
              """,
              [id]
            ),
          do: %{
            acquisition: id,
            stream: stream,
            fence: fence,
            receipt: receipt,
            index_digest: digest,
            index: index,
            descriptor: descriptor,
            state: state
          }

    manifests =
      for [digest, body] <-
            S.rows(tx, "SELECT digest,body FROM acquisition_manifests WHERE acquisition_id=$1", [
              id
            ]),
          do: %{acquisition: id, digest: digest, body: body}

    frozen =
      for [freeze_id, digest, bytes] <-
            S.rows(
              tx,
              "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
              [id]
            ),
          do: %{acquisition: id, freeze_id: freeze_id, digest: digest, bytes: bytes}

    {key,
     %{acquisitions: [acquisition], attempts: attempts, manifests: manifests, frozen: frozen}}
  end

  @doc "Reverse namespace proof using the unique artifact-key index."
  def artifact_keys_present(db, keys) when is_list(keys) and length(keys) <= 128 do
    S.write(db, fn tx ->
      rows =
        S.rows(
          tx,
          "SELECT artifact_key,id FROM acquisitions WHERE artifact_key=ANY($1::text[])",
          [keys]
        )

      Enum.all?(rows, fn [key, id] -> Serialization.sha256(id) == key end) and
        MapSet.new(Enum.map(rows, &hd/1)) == MapSet.new(keys)
    end)
  end

  defp catalog_acquisition!(tx, id, artifact_key, descriptors, state) do
    unless artifact_key == Serialization.sha256(id), do: S.abort(tx, :artifact_identity_mismatch)
    %{id: id, artifact_key: artifact_key, descriptors: descriptors, state: state}
  end

  defp require_catalog_mode!(tx, :blocked) do
    unless S.rows(
             tx,
             "SELECT recovery_state FROM deployment_identity WHERE singleton FOR SHARE",
             []
           ) == [["blocked"]], do: S.abort(tx, :admissions_must_be_blocked)

    require_quiesced!(tx)
  end

  defp require_catalog_mode!(tx, :maintenance) do
    S.writable!(tx)
  end

  defp require_catalog_mode!(_, _), do: :ok

  @doc """
  Diagnostic aggregate comparison only. Numeric WAL LSN and a catalog match do not
  establish a native backup cut or exclusive writer custody. Never unblock a restore.
  """
  def verify_aggregate(db, bytes, digest, proof) do
    with {:ok, inventory} <- inspect_inventory(bytes, digest), :ok <- root_proof(proof) do
      S.write(db, fn tx ->
        verify_aggregate_inventory(tx, inventory, digest, proof)
      end)
    end
  end

  defp verify_aggregate_inventory(tx, inventory, digest, proof) do
    [[uuid, cut, state, migration]] =
      S.rows(
        tx,
        "SELECT deployment_uuid::text,restored_cut_point,recovery_state,migration_sha256 FROM " <>
          "deployment_identity WHERE singleton FOR UPDATE",
        []
      )

    unless state == "blocked" and inventory["deployment_uuid"] == uuid and
             inventory["migration_sha256"] == migration and lsn?(cut),
           do: S.abort(tx, :restore_identity_conflict)

    unless S.rows(tx, "SELECT $1::text::pg_lsn >= $2::text::pg_lsn", [
             inventory["cut_point"],
             cut
           ]) == [
             [true]
           ],
           do: S.abort(tx, :authority_precedes_restored_cut_point)

    require_quiesced!(tx)

    unless catalog(tx) == inventory["catalog"],
      do: S.abort(tx, :missing_or_changed_post_cut_point_facts)

    verify_artifacts!(tx, proof)
    unless root_proof(proof) == :ok, do: S.abort(tx, :root_ownership_unverified)

    # Until native backup/timeline identity and offline writer exclusion are
    # established, a matching diagnostic is not restore authority.
    digest
  end

  defp require_quiesced!(tx) do
    unless S.rows(
             tx,
             "SELECT count(*) FROM stream_attempts WHERE attempt_state IN ('open','unknown')",
             []
           ) == [[0]] and
             S.rows(
               tx,
               "SELECT count(*) FROM acquisitions WHERE state IN " <>
                 "('reserved','capturing','settlement_pending') OR settlement_run_id IS NOT NULL",
               []
             ) == [[0]] and
             S.rows(tx, "SELECT count(*) FROM outbox_deliveries WHERE status='dispatching'", []) ==
               [[0]],
           do: S.abort(tx, :effects_not_settled)
  end

  # Intermediate exact semantic row catalog. The remaining bounded streaming
  # file and native backup cut proof must replace this aggregate envelope before
  # release. No secret or clinical payload is emitted into the inventory itself.
  defp catalog(tx) do
    bounded_catalog!(tx)

    queries = authority_queries()

    tables =
      Map.new(queries, fn {name, key_length, query} ->
        records =
          Enum.map(S.rows(tx, query, []), fn row ->
            %{
              "key_sha256" => row_digest(name, Enum.take(row, key_length)),
              "row_sha256" => row_digest(name, row)
            }
          end)

        {name, records}
      end)

    sequences =
      Map.new(["acquisition_facts_ordinal_seq", "delivery_attempts_ordinal_seq"], fn name ->
        [row] = S.rows(tx, "SELECT last_value,is_called FROM " <> name, [])
        {name, row_digest(name, row)}
      end)

    %{
      "tables" => tables,
      "sequences" => sequences,
      "normalization" =>
        "deployment_identity.recovery_state,restored_cut_point,reconciliation_digest excluded"
    }
  end

  # One schema-declared projection is shared by the intermediate aggregate
  # fixture and streaming authority traversal. Keys are the ORDER BY columns.
  defp authority_queries do
    [
      {"deployment_identity", 1,
       "SELECT singleton,deployment_uuid::text,revision,schema_fingerprint,migration_sha256 FROM deployment_identity ORDER BY singleton"},
      {"encounters", 1,
       "SELECT id,patient_actor,clinician_actor,closed_at FROM encounters ORDER BY id"},
      {"browser_sessions", 1,
       "SELECT id,encounter_id,actor,role,expires_at,revoked FROM browser_sessions ORDER BY id"},
      {"encounter_exports", 1,
       "SELECT encounter_id,destination,patient_ref,encounter_ref,conditional_create_qualified,qualification_ref FROM encounter_exports ORDER BY encounter_id"},
      {"device_credentials", 1,
       "SELECT device_id,token_hash,revoked FROM device_credentials ORDER BY device_id"},
      {"device_grants", 3,
       "SELECT encounter_id,device_id,profile,site,expires_at,authorized_by,revoked FROM device_grants ORDER BY encounter_id,device_id,profile"},
      {"acquisitions", 1,
       "SELECT id,artifact_key,encounter_id,source_kind,principal,profile,state,disposition,blocked_reason,verification_attempts,settlement_next_due_at,settlement_failures,settlement_failure_class,settlement_run_id,evidence_bytes,fact_count,event_count,parent_acquisition_id,created_at FROM acquisitions ORDER BY id"},
      {"browser_creations", 3,
       "SELECT encounter_id,actor,request_id,page,session_id,acquisition_id,binding_hash,binding_secret FROM browser_creations ORDER BY encounter_id,actor,request_id"},
      {"acquisition_sessions", 1,
       "SELECT id,encounter_id,source_kind,principal,profile,device_id,patient_actor,browser_session,boot,site,descriptors,generation,lease_hash,authority_state,connection_state,expires_at,maximum_at,final_inventory,frozen_at,frozen_generation FROM acquisition_sessions ORDER BY id"},
      {"stream_attempts", 1,
       "SELECT fence,acquisition_id,stream,number,generation,attempt_state,receipt,terminal_status,terminal_reason,sealed_index,index_digest FROM stream_attempts ORDER BY fence"},
      {"acquisition_facts", 1,
       "SELECT ordinal,acquisition_id,kind,fact,recorded_at FROM acquisition_facts ORDER BY ordinal"},
      {"measurement_events", 2,
       "SELECT acquisition_id,event_id,seq,fingerprint,body,received_at FROM measurement_events ORDER BY acquisition_id,event_id"},
      {"device_commands", 1,
       "SELECT id,acquisition_id,fingerprint,request_id,request,state,result,expires_at,updated_at,readback_count FROM device_commands ORDER BY id"},
      {"acquisition_frozen_inputs", 1,
       "SELECT acquisition_id,freeze_id,digest,encode(bytes,'base64'),frozen_at FROM acquisition_frozen_inputs ORDER BY acquisition_id"},
      {"acquisition_manifests", 1,
       "SELECT acquisition_id,encounter_id,digest,body,promoted_at,freeze_id,frozen_digest FROM acquisition_manifests ORDER BY acquisition_id"},
      {"manual_evidence", 1,
       "SELECT id,encounter_id,actor,effective_at,body,digest FROM manual_evidence ORDER BY id"},
      {"reviews", 1,
       "SELECT id,encounter_id,actor,request_id,request_content,request_digest,choice,decided_at,acquisition_id,manifest_digest,manual_id,manual_digest,repeat_id FROM reviews ORDER BY id"},
      {"observations", 1,
       "SELECT id,encounter_id,decision_id,actor,effective_at,body,digest FROM observations ORDER BY id"},
      {"outbox_deliveries", 1,
       "SELECT id,encounter_id,observation_id,identifier_system,identifier_value,status,destination,references_json,mapping_version,resource,encode(resource_bytes,'base64'),fingerprint,conditional_qualified,qualification_ref,claim_token,attempt_id,lease_until,remote_ref,proof,last_error,next_due_at,executions FROM outbox_deliveries ORDER BY id"},
      {"delivery_attempts", 1,
       "SELECT ordinal,delivery_id,attempt_id,token,stage,outcome,conditional_protected,evidence_ref,at,settlement_actor,settlement_proof_digest FROM delivery_attempts ORDER BY ordinal"}
    ]
  end

  @doc "Close target database admission on the sole offline backend. Never terminate peers."
  def exclude_writers(%Postgres{lane: :offline} = db, %Postgres{lane: :offline} = admin) do
    with {:ok, {cluster, database, oid}} <- exclusion_target(db) do
      result =
        S.write(admin, fn tx ->
          close_database_admission!(tx, cluster, database, oid)
        end)

      case result do
        {:ok, :ok} -> check_exclusion(db)
        {:error, :commit_unknown} -> check_exclusion(db)
        error -> error
      end
    end
  end

  def exclude_writers(_, _), do: {:error, :offline_lane_required}

  defp exclusion_target(db) do
    S.write(db, fn tx ->
      [[name, oid, _, exclusive, unprepared, primary]] = exclusion_state(tx)

      unless exclusive and unprepared and primary,
        do: S.abort(tx, :offline_writer_exclusion_unproved)

      [[cluster]] = S.rows(tx, "SELECT system_identifier::text FROM pg_control_system()", [])
      {cluster, name, oid}
    end)
  end

  defp close_database_admission!(tx, cluster, database, oid) do
    # PostgreSQL forbids changing admission from a connection to the target itself.
    case S.rows(
           tx,
           """
           SELECT format('ALTER DATABASE %I ALLOW_CONNECTIONS false',d.datname)
           FROM pg_database d CROSS JOIN pg_control_system() c
           WHERE d.datname=$1 AND d.oid::text=$2 AND c.system_identifier::text=$3
             AND d.datname<>current_database() AND NOT pg_is_in_recovery()
           """,
           [database, oid, cluster]
         ) do
      [[statement]] ->
        S.rows(tx, statement, [])
        :ok

      _ ->
        S.abort(tx, :maintenance_database_mismatch)
    end
  end

  defp check_exclusion(db) do
    S.write(db, fn tx ->
      require_offline_exclusion!(tx)
      :ok
    end)
  end

  @doc "Commit and read back a blocked marker before any physical backup starts."
  def block_offline(%Postgres{lane: :offline} = db) do
    with {:ok, {uuid, cut, state}} <- S.write(db, &block_candidate!/1),
         {:ok, :ok} <- Postgres.verify_existing(db, uuid),
         :ok <- persist_block(db, uuid, cut, state),
         {:ok, %{"deployment_uuid" => ^uuid, "blocked_cut_point" => ^cut} = identity} <-
           offline_identity(db) do
      {:ok, identity}
    else
      {:ok, _} -> {:error, :blocked_marker_unverified}
      error -> error
    end
  end

  def block_offline(_), do: {:error, :offline_lane_required}

  defp block_candidate!(tx) do
    require_offline_exclusion!(tx)
    require_quiesced!(tx)

    case S.rows(
           tx,
           "SELECT deployment_uuid::text,recovery_state,restored_cut_point FROM deployment_identity WHERE singleton",
           []
         ) do
      [[uuid, "current", _]] ->
        [[cut]] = S.rows(tx, "SELECT pg_current_wal_lsn()::text", [])
        {uuid, cut, :current}

      [[uuid, "blocked", cut]] ->
        unless lsn?(cut), do: S.abort(tx, :invalid_cut_point)
        {uuid, cut, :blocked}

      _ ->
        S.abort(tx, :incompatible_deployment)
    end
  end

  defp persist_block(_db, _uuid, _cut, :blocked), do: :ok

  defp persist_block(db, uuid, cut, :current) do
    result =
      S.write(db, fn tx ->
        require_offline_exclusion!(tx)
        require_quiesced!(tx)

        unless S.rows(
                 tx,
                 "UPDATE deployment_identity SET recovery_state='blocked',restored_cut_point=$2,reconciliation_digest=NULL WHERE singleton AND deployment_uuid=$1::text::uuid AND recovery_state='current' RETURNING deployment_uuid::text",
                 [uuid, cut]
               ) == [[uuid]],
               do: S.abort(tx, :restore_identity_conflict)

        :ok
      end)

    case result do
      {:ok, :ok} -> :ok
      # only exact independent readback can establish success
      {:error, :commit_unknown} -> :ok
      error -> error
    end
  end

  @doc "Check real target-database writer exclusion and quiescence on the offline connection."
  def offline_identity(%Postgres{lane: :offline} = db) do
    S.write(db, fn tx ->
      require_offline_exclusion!(tx)
      require_quiesced!(tx)

      unless S.rows(
               tx,
               """
               SELECT count(*) FROM acquisitions a
               WHERE a.state='finalizing' AND NOT EXISTS(
                 SELECT 1 FROM acquisition_frozen_inputs f WHERE f.acquisition_id=a.id)
               """,
               []
             ) == [[0]], do: S.abort(tx, :missing_frozen_authority)

      offline_deployment!(tx)
    end)
  end

  def offline_identity(_), do: {:error, :offline_lane_required}

  @doc "Durably block admissions after a confirmed historical integrity contradiction."
  def block_integrity(%Postgres{} = db) do
    S.write(db, fn tx ->
      case S.rows(
             tx,
             "UPDATE deployment_identity SET recovery_state='blocked',restored_cut_point=pg_current_wal_lsn()::text,reconciliation_digest=NULL WHERE singleton RETURNING deployment_uuid::text,restored_cut_point",
             []
           ) do
        [[uuid, cut]] -> %{deployment_uuid: uuid, cut_point: cut}
        _ -> S.abort(tx, :restore_identity_conflict)
      end
    end)
  end

  @doc "Parse and validate a native PostgreSQL backup-cut proof JSON file."
  def parse_backup_cut(path) when is_binary(path) do
    with true <- Path.type(path) == :absolute and path == Path.expand(path),
         {:ok, %{type: :regular, size: size}} when size in 2..65_536 <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok,
          %{
            "schema" => "medfabric.native-backup-cut.v1",
            "deployment_uuid" => uuid,
            "system_identifier" => system_id,
            "timeline_id" => timeline_id,
            "cut_lsn" => cut_lsn,
            "manifest_sha256" => manifest_sha
          } = cut} <- JSON.decode(bytes),
         true <-
           is_binary(uuid) and is_binary(system_id) and Regex.match?(~r/\A[0-9]+\z/, system_id) and
             is_integer(timeline_id) and timeline_id >= 1 and lsn?(cut_lsn) and
             is_binary(manifest_sha) and Regex.match?(~r/\A[0-9a-f]{64}\z/, manifest_sha) do
      {:ok, cut}
    else
      _ -> {:error, :invalid_native_backup_cut}
    end
  end

  def parse_backup_cut(_), do: {:error, :invalid_native_backup_cut}

  @doc """
  Authorize an offline restore only after writer exclusion, quiescence, native
  cluster/timeline/LSN backup-cut verification, full cold artifact proof, and
  streaming 20-table semantic inventory verification all match.
  """
  def reconcile_offline(%Postgres{lane: :offline} = db, digest, backup_cut)
      when is_binary(digest) and is_map(backup_cut) do
    with true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
         {:ok, identity} <- offline_identity(db),
         :ok <- validate_backup_cut_match(db, identity, backup_cut),
         :ok <- persist_reconcile(db, identity["deployment_uuid"], digest),
         {:ok, :current} <- verify_reconciled(db, identity["deployment_uuid"], digest) do
      {:ok,
       %{
         deployment_uuid: identity["deployment_uuid"],
         recovery_state: "current",
         reconciliation_digest: digest,
         system_identifier: identity["cluster_system_identifier"],
         timeline_id: identity["checkpoint_timeline"]
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :restore_reconcile_refused}
    end
  end

  def reconcile_offline(_, _, _), do: {:error, :offline_lane_required}

  defp validate_backup_cut_match(db, identity, backup_cut) do
    live_timeline = String.to_integer(identity["checkpoint_timeline"])

    cond do
      backup_cut["deployment_uuid"] != identity["deployment_uuid"] ->
        {:error, :restore_identity_conflict}

      backup_cut["system_identifier"] != identity["cluster_system_identifier"] ->
        {:error, :backup_cut_cluster_mismatch}

      live_timeline < backup_cut["timeline_id"] ->
        {:error, :backup_cut_timeline_mismatch}

      true ->
        verify_cut_lsn(db, identity["blocked_cut_point"], backup_cut["cut_lsn"])
    end
  end

  defp verify_cut_lsn(db, blocked_cut, backup_lsn) do
    case S.write(db, fn tx ->
           require_offline_exclusion!(tx)

           S.rows(tx, "SELECT $1::text::pg_lsn >= $2::text::pg_lsn", [blocked_cut, backup_lsn]) ==
             [[true]]
         end) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :authority_precedes_restored_cut_point}
      error -> error
    end
  end

  defp persist_reconcile(db, uuid, digest) do
    result =
      S.write(db, fn tx ->
        require_offline_exclusion!(tx)
        require_quiesced!(tx)

        unless S.rows(
                 tx,
                 "UPDATE deployment_identity SET recovery_state='current',reconciliation_digest=$2 WHERE singleton AND deployment_uuid=$1::text::uuid AND recovery_state='blocked' RETURNING deployment_uuid::text",
                 [uuid, digest]
               ) == [[uuid]],
               do: S.abort(tx, :restore_identity_conflict)

        :ok
      end)

    case result do
      {:ok, :ok} -> :ok
      {:error, :commit_unknown} -> :ok
      error -> error
    end
  end

  defp verify_reconciled(db, uuid, digest) do
    S.write(db, fn tx ->
      require_offline_exclusion!(tx)

      case S.rows(
             tx,
             "SELECT recovery_state,reconciliation_digest FROM deployment_identity WHERE singleton AND deployment_uuid=$1::text::uuid",
             [uuid]
           ) do
        [["current", ^digest]] -> :current
        _ -> S.abort(tx, :restore_reconcile_unverified)
      end
    end)
  end

  defp offline_deployment!(tx) do
    case S.rows(
           tx,
           "SELECT deployment_uuid::text,revision,migration_sha256,schema_fingerprint,recovery_state,restored_cut_point FROM deployment_identity WHERE singleton",
           []
         ) do
      [[uuid, 3, migration, fingerprint, "blocked", cut]] ->
        unless lsn?(cut), do: S.abort(tx, :invalid_cut_point)
        [[system_id]] = S.rows(tx, "SELECT system_identifier::text FROM pg_control_system()", [])
        [[timeline]] = S.rows(tx, "SELECT timeline_id FROM pg_control_checkpoint()", [])

        %{
          "deployment_uuid" => uuid,
          "revision" => "3",
          "migration_sha256" => migration,
          "schema_fingerprint" => fingerprint,
          "blocked_cut_point" => cut,
          "cluster_system_identifier" => system_id,
          "checkpoint_timeline" => to_string(timeline),
          "normalization_policy" => "restore-lifecycle-fields-excluded.v1"
        }

      _ ->
        S.abort(tx, :admissions_must_be_blocked)
    end
  end

  # ALLOW_CONNECTIONS=false prevents reconnect/new client admission, including
  # superusers. Prepared transactions and other existing backends are refused.
  # The trusted maintenance role must not re-enable connections during proof.
  defp require_offline_exclusion!(tx) do
    unless match?([[_, _, true, true, true, true]], exclusion_state(tx)),
      do: S.abort(tx, :offline_writer_exclusion_unproved)
  end

  defp exclusion_state(tx) do
    S.rows(
      tx,
      """
      SELECT d.datname,d.oid::text,NOT d.datallowconn,
             NOT EXISTS(SELECT 1 FROM pg_stat_activity a WHERE a.datid=d.oid AND a.pid<>pg_backend_pid()),
             NOT EXISTS(SELECT 1 FROM pg_prepared_xacts p WHERE p.database=d.datname),
             NOT pg_is_in_recovery()
      FROM pg_database d WHERE d.datname=current_database()
      """,
      []
    )
  end

  @doc "Stream exact semantic row/sequence hashes, one keyset row per transaction."
  def stream_authority(%Postgres{lane: :offline} = db, emit) when is_function(emit, 1) do
    with {:ok, identity} <- offline_identity(db),
         :ok <- stream_tables(db, authority_queries(), emit),
         :ok <- stream_sequences(db, emit),
         {:ok, ^identity} <- offline_identity(db) do
      :ok
    else
      {:ok, _} -> {:error, :offline_identity_changed}
      error -> error
    end
  end

  def stream_authority(_, _), do: {:error, :offline_lane_required}

  defp stream_tables(db, queries, emit) do
    Enum.reduce_while(queries, :ok, fn {name, key_length, query}, :ok ->
      # All SQL fragments are schema constants, never input strings. Fetch
      # only one legal maximum-sized row; no OFFSET or global history cap.
      [projection, order] = String.split(query, " ORDER BY ", parts: 2)

      projection =
        projection
        |> String.replace("encode(bytes,'base64')", "bytes")
        |> String.replace("encode(resource_bytes,'base64')", "resource_bytes")

      keys = String.split(order, ",")
      true = length(keys) == key_length

      with :ok <- emit.(%{"kind" => "table", "table" => name}),
           {:ok, count} <- stream_rows(db, name, projection, keys, nil, 0, emit),
           :ok <- emit.(%{"kind" => "table_end", "table" => name, "count" => to_string(count)}) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp stream_rows(db, table, projection, keys, cursor, count, emit) do
    order = Enum.join(keys, ",")

    {where, args} =
      if is_nil(cursor) do
        {"", []}
      else
        params = Enum.map_join(1..length(keys), ",", &("$" <> to_string(&1)))
        {" WHERE ROW(" <> order <> ") > ROW(" <> params <> ")", cursor}
      end

    result =
      S.write(db, fn tx ->
        require_offline_exclusion!(tx)
        S.rows(tx, projection <> where <> " ORDER BY " <> order <> " LIMIT 1", args)
      end)

    case result do
      {:ok, []} ->
        {:ok, count}

      {:ok, [row]} ->
        key = Enum.take(row, length(keys))

        with true <- key != cursor,
             :ok <-
               emit.(%{
                 "kind" => "row",
                 "table" => table,
                 "key_sha256" => row_digest(table, key),
                 "row_sha256" => stream_row_digest(table, row)
               }) do
          stream_rows(db, table, projection, keys, key, count + 1, emit)
        else
          false -> {:error, :invalid_inventory_cursor}
          error -> error
        end

      error ->
        error
    end
  end

  # Tag bytea distinctly and bind length and digest, never emit raw bytes.
  defp stream_row_digest(table, row) do
    row =
      case table do
        "acquisition_frozen_inputs" -> List.update_at(row, 3, &bytea_value/1)
        "outbox_deliveries" -> List.update_at(row, 10, &bytea_value/1)
        _ -> row
      end

    row_digest(table, row)
  end

  defp bytea_value(nil), do: nil

  defp bytea_value(bytes) when is_binary(bytes),
    do: {:bytea, byte_size(bytes), Serialization.sha256(bytes)}

  defp stream_sequences(db, emit) do
    Enum.reduce_while(
      ["acquisition_facts_ordinal_seq", "delivery_attempts_ordinal_seq"],
      :ok,
      fn name, :ok ->
        result =
          S.write(db, fn tx ->
            require_offline_exclusion!(tx)
            S.rows(tx, "SELECT last_value,is_called FROM " <> name, [])
          end)

        with {:ok, [row]} <- result,
             :ok <-
               emit.(%{
                 "kind" => "sequence",
                 "name" => name,
                 "row_sha256" => row_digest(name, row)
               }) do
          {:cont, :ok}
        else
          error -> {:halt, error}
        end
      end
    )
  end

  defp row_digest(name, row),
    do:
      Serialization.sha256(
        CanonicalJSON.encode(["medfabric.authority-row.v3", name, normalize(row)])
      )

  defp bounded_catalog!(tx) do
    _bytes =
      Enum.reduce(@catalog_tables, 0, fn table, total ->
        [[count, bytes]] =
          S.rows(
            tx,
            "SELECT count(*),COALESCE(sum(octet_length(row_to_json(t)::text)),0)::bigint FROM " <>
              table <> " t",
            []
          )

        # SQL JSON includes all native values; charge additional canonical scalar
        # wrappers and inventory envelopes before allocating the decoded catalog.
        charge = total + bytes + count * 1024
        unless charge <= @maximum_inventory, do: S.abort(tx, :inventory_capacity)
        charge
      end)

    :ok
  end

  defp normalize({:bytea, size, digest}), do: ["bytea", to_string(size), digest]

  defp normalize(%DateTime{} = value),
    do: ["timestamp_us", to_string(DateTime.to_unix(value, :microsecond))]

  defp normalize(%Decimal{} = value), do: ["decimal", Decimal.to_string(value, :normal)]
  defp normalize(value) when is_integer(value), do: ["integer", to_string(value)]
  defp normalize(value) when is_binary(value), do: ["text", value]
  defp normalize(value) when is_boolean(value), do: ["boolean", value]
  defp normalize(nil), do: ["null"]
  defp normalize(value) when is_list(value), do: ["array", Enum.map(value, &normalize/1)]

  defp normalize(value) when is_map(value) and not is_struct(value),
    do: ["object", Map.new(value, fn {k, v} -> {k, normalize(v)} end)]

  defp root_proof(%{
         root_owner: owner,
         root: root,
         root_token: token,
         prefixes: prefixes,
         manifests: manifests
       })
       when is_pid(owner) and is_binary(root) and is_reference(token) and is_list(prefixes) and
              is_map(manifests) do
    if RootAuthority.check(owner, root, %{root: root, token: token}) == :ok,
      do: :ok,
      else: {:error, :root_ownership_unverified}
  catch
    :exit, _ -> {:error, :root_ownership_unverified}
  end

  defp root_proof(_), do: {:error, :root_ownership_unverified}

  defp verify_artifacts!(tx, proof) do
    expected =
      S.rows(
        tx,
        "SELECT fence,receipt,index_digest,attempt_state FROM stream_attempts WHERE receipt " <>
          "IS " <>
          "NOT NULL ORDER BY fence",
        []
      )

    prefixes = Enum.sort_by(proof.prefixes, & &1.fence)
    unless length(prefixes) == length(expected), do: S.abort(tx, :artifact_inventory_incomplete)

    Enum.zip(expected, prefixes)
    |> Enum.each(&verify_prefix!(tx, proof, &1))

    manifests =
      S.rows(
        tx,
        "SELECT acquisition_id,digest,body FROM acquisition_manifests ORDER BY acquisition_id",
        []
      )

    unless map_size(proof.manifests) == length(manifests),
      do: S.abort(tx, :manifest_inventory_incomplete)

    Enum.each(manifests, fn [id, digest, body] ->
      bytes = proof.manifests[id]

      unless is_binary(bytes) and Serialization.sha256(bytes) == digest and
               CanonicalJSON.encode(body) == bytes,
             do: S.abort(tx, :manifest_inventory_conflict)
    end)
  end

  defp verify_prefix!(
         tx,
         proof,
         {[fence, receipt, digest, state], %MedEx.Storage.RecoveredPrefix{} = prefix}
       ) do
    provenance = prefix.provenance

    unless prefix.fence == fence and Receipt.exact_prefix?(receipt, prefix.receipt) and
             (state != "terminal" or (prefix.sealed and prefix.index_digest == digest)) and
             provenance[:scope] == :full_journal and provenance[:receipt] == prefix.receipt and
             same_root?(provenance, proof),
           do: S.abort(tx, :artifact_inventory_conflict)
  end

  defp verify_prefix!(tx, _, _), do: S.abort(tx, :artifact_inventory_conflict)

  defp same_root?(provenance, proof) do
    provenance[:root_owner] == proof.root_owner and
      provenance[:root_token] == proof.root_token and provenance[:root] == proof.root
  end

  defp lsn?(value),
    do: is_binary(value) and Regex.match?(~r/\A[0-9A-F]{1,8}\/[0-9A-F]{1,8}\z/, value)
end
