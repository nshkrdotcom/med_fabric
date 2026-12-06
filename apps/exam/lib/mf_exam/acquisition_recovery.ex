defmodule MedFabric.Exam.AcquisitionRecovery do
  @moduledoc "Offline verification of an already blocked namespace using actual journals, manifests and semantic inventory. Verification alone never resumes service."
  alias MedEx.{CanonicalJSON, Receipt, Serialization}
  alias MedEx.Storage.EffectiveUID
  alias MedEx.Storage.File, as: Storage
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Exam.{AcquisitionIngress, AcquisitionManifest, Context, DeviceRootLock}
  alias MedFabric.Store.{AcquisitionSessions, Postgres, Recovery}
  alias MedFabric.Store.Recovery.Inventory

  @doc "Startup reconciles physical effects under gates before admission; catalog inspection itself never projects progress."
  def startup(context) do
    with {:ok, names} <- startup_namespace(context),
         :ok <- startup_pages(context, "", names, :namespace),
         :ok <- startup_pages(context, "", names, :reconcile),
         :ok <- startup_pages(context, "", names, :verify),
         {:ok, ^names} <- startup_namespace(context) do
      :ok
    else
      {:ok, _} -> {:error, :artifact_catalog_changed}
      error -> error
    end
  end

  defp startup_namespace(context) do
    base = Path.join(context.artifact_dir, "acquisitions-v4")

    with {:ok, root_entries} <- File.ls(context.artifact_dir),
         true <-
           Enum.all?(
             root_entries,
             &(&1 in ["deployment-v4.json", "capture-service.lock", "acquisitions-v4"])
           ),
         {:ok, names} <- children(base),
         true <- Enum.all?(names, &Regex.match?(~r/\A[0-9a-f]{64}\z/, &1)),
         :ok <- reverse_namespace(context, names) do
      {:ok, MapSet.new(names)}
    else
      false -> {:error, :unaccounted_root_artifacts}
      error -> error
    end
  end

  defp reverse_namespace(context, names) do
    names
    |> Enum.chunk_every(128)
    |> Enum.reduce_while(:ok, fn keys, :ok ->
      case Recovery.artifact_keys_present(context.db, keys) do
        {:ok, true} -> {:cont, :ok}
        _ -> {:halt, {:error, :unaccounted_acquisition_artifacts}}
      end
    end)
  end

  defp startup_pages(context, cursor, names, phase) do
    case Recovery.artifact_catalog_page(context.db, :startup, cursor) do
      {:ok, :end} ->
        :ok

      {:ok, {key, catalog}} when key > cursor ->
        with :ok <- startup_page(context, key, catalog, names, phase),
             do: startup_pages(context, key, names, phase)

      {:ok, _} ->
        {:error, :invalid_artifact_page}

      error ->
        error
    end
  end

  defp startup_page(context, key, catalog, names, :namespace) do
    if MapSet.member?(names, key) do
      base = Path.join(context.artifact_dir, "acquisitions-v4")

      case namespace_acquisition(context, base, key, hd(catalog.acquisitions), catalog) do
        {:cont, :ok} -> :ok
        {:halt, error} -> error
      end
    else
      :ok
    end
  end

  defp startup_page(context, _, catalog, _, :reconcile),
    do: reconcile_startup_attempts(context, catalog)

  defp startup_page(context, key, catalog, names, :verify) do
    with :ok <- startup_page(context, key, catalog, names, :namespace),
         {:ok, installed} <- manifests(context, catalog.manifests),
         do: verify_frozen(context, catalog, installed)
  end

  defp reconcile_startup_attempts(context, catalog) do
    Enum.reduce_while(catalog.acquisitions, :ok, fn acquisition, :ok ->
      result =
        Enum.reduce_while(Enum.sort(acquisition.descriptors), :ok, fn {name, descriptor}, :ok ->
          reconcile_startup_stream(context, acquisition, name, descriptor, catalog.attempts)
        end)

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    end)
  end

  defp reconcile_startup_stream(context, acquisition, name, descriptor, attempts) do
    id = acquisition.id
    entries = Enum.filter(attempts, &(&1.acquisition == id and &1.stream == name))

    with {:ok, spec} <- Serialization.stream_spec(descriptor),
         :ok <- AcquisitionIngress.acquire_gate(context, id, name) do
      result = startup_stream_prefix(context, acquisition, name, spec, entries)
      finish_startup_gate(context.root_owner, {id, name}, result)
    else
      error -> {:halt, error}
    end
  end

  defp startup_stream_prefix(context, %{id: id, state: state}, name, spec, _entries)
       when state in ["capturing", "settlement_pending"] do
    with {:ok, attempts} <-
           AcquisitionSessions.settlement(Context.effects(context), id, fn tx, _ ->
             AcquisitionSessions.attempts(tx, id, name)
           end),
         {:ok, _} <- AcquisitionIngress.recover_previous(context, id, name, spec, attempts),
         do: :ok
  end

  defp startup_stream_prefix(context, _acquisition, _name, _spec, entries) do
    case prefixes(context, entries) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp finish_startup_gate(owner, key, :ok) do
    case DeviceRootLock.release(owner, key) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp finish_startup_gate(owner, key, result) do
    DeviceRootLock.poison(owner, key)
    {:halt, result}
  end

  @doc "Read-only offline semantic inventory with full artifact verification; never unblocks a deployment."
  def inventory_file(context, path), do: offline_file(context, path, &Inventory.write/2)

  @doc "Compare a semantic inventory under the same offline custody; never authorizes a restore."
  def verify_inventory_file(context, path), do: offline_file(context, path, &Inventory.verify/2)

  @doc "Block and verify a semantic inventory without releasing target or root custody."
  def block_inventory(context, maintenance, path) do
    with :ok <- inventory_path(context, path),
         {:error, :enoent} <- File.lstat(path),
         {:ok, :ok} <- Recovery.exclude_writers(context.db, maintenance),
         {:ok, identity} <- Recovery.block_offline(context.db),
         {:ok, digest} <- inventory_file(context, path),
         {:ok, ^digest} <- verify_inventory_file(context, path),
         {:ok, ^identity} <- Recovery.offline_identity(context.db) do
      {:ok, %{identity: identity, semantic_inventory_sha256: digest}}
    else
      {:error, _} = error -> error
      _ -> {:error, :offline_inventory_unverified}
    end
  end

  defp inventory_path(context, path) do
    with :ok <- Inventory.validate_path(path),
         false <- path == context.artifact_dir,
         false <- String.starts_with?(path, context.artifact_dir <> "/") do
      :ok
    else
      _ -> {:error, :untrusted_inventory_path}
    end
  end

  defp offline_file(context, path, operation) do
    with :ok <- inventory_path(context, path),
         {:ok, identity} <- Recovery.offline_identity(context.db),
         {:ok, :ok} <- Postgres.verify_existing(context.db, identity["deployment_uuid"]),
         {:ok, proof} <- RootAuthority.request(context.root_owner, context.artifact_dir),
         {:ok, uid} <- EffectiveUID.resolve(),
         :ok <-
           DeviceRootLock.Filesystem.verify_identity(
             context.artifact_dir,
             identity["deployment_uuid"],
             uid
           ),
         {:ok, names} <- startup_namespace(context),
         :ok <- offline_pages(context, "", names, proof, identity),
         {:ok, ^names} <- startup_namespace(context),
         {:ok, ^identity} <- Recovery.offline_identity(context.db),
         :ok <- RootAuthority.check(context.root_owner, context.artifact_dir, proof),
         {:ok, digest} <- operation.(context.db, path),
         {:ok, ^identity} <- Recovery.offline_identity(context.db),
         :ok <- RootAuthority.check(context.root_owner, context.artifact_dir, proof) do
      {:ok, digest}
    else
      {:error, _} = error -> error
      _ -> {:error, :offline_inventory_unverified}
    end
  end

  defp offline_pages(context, cursor, names, proof, identity) do
    with :ok <- RootAuthority.check(context.root_owner, context.artifact_dir, proof),
         {:ok, ^identity} <- Recovery.offline_identity(context.db) do
      offline_next_page(context, cursor, names, proof, identity)
    else
      {:error, _} = error -> error
      _ -> {:error, :offline_identity_changed}
    end
  end

  defp offline_next_page(context, cursor, names, proof, identity) do
    case Recovery.artifact_catalog_page(context.db, :blocked, cursor) do
      {:ok, :end} ->
        :ok

      {:ok, {key, catalog}} when key > cursor ->
        with :ok <- offline_page(context, key, catalog, names),
             do: offline_pages(context, key, names, proof, identity)

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_artifact_page}
    end
  end

  defp offline_page(context, key, catalog, names) do
    with {:ok, held} <- gates(context, catalog) do
      result =
        with :ok <- startup_page(context, key, catalog, names, :namespace),
             {:ok, recovered} <- prefixes(context, catalog.attempts),
             true <- Enum.all?(recovered, &(&1.provenance[:scope] == :full_journal)),
             {:ok, installed} <- manifests(context, catalog.manifests),
             :ok <- verify_frozen(context, catalog, installed) do
          {:ok, :verified}
        else
          {:error, _} = error -> error
          _ -> {:error, :offline_artifact_mismatch}
        end

      # Unknown physical cleanup poisons the gates rather than manufacturing retirement.
      cleanup = Enum.map(held, &settle_gate(context, &1, result))

      case {result, Enum.all?(cleanup, &(&1 == :ok))} do
        {{:ok, :verified}, true} -> :ok
        {{:error, _} = error, _} -> error
        _ -> {:error, :offline_cleanup_unproved}
      end
    end
  end

  defp verify_frozen(context, catalog, installed) do
    frozen = Map.new(catalog.frozen, &{&1.acquisition, &1})

    if Enum.all?(catalog.frozen, &(Serialization.sha256(&1.bytes) == &1.digest)) and
         Enum.all?(installed, &frozen_manifest?(context, frozen, &1)),
       do: :ok,
       else: {:error, :frozen_manifest_mismatch}
  end

  defp frozen_manifest?(context, frozen, {id, bytes}) do
    case frozen[id] do
      nil -> false
      entry -> AcquisitionManifest.verify_candidate(context, entry, bytes) == :ok
    end
  end

  @doc "Capture a quiesced authority inventory only after every artifact agrees with its current durable SQL projection."
  def inventory(context) do
    with_catalog(context, fn proof ->
      with {:ok, inventory} <- Recovery.inventory(context.db),
           {:ok, _} <- Recovery.inspect_inventory(inventory.bytes, inventory.digest),
           :ok <- validate_projection(context, proof) do
        {:ok, inventory}
      end
    end)
  end

  @doc "Compare the legacy aggregate diagnostic under root and stream gates; never resume service."
  def verify_aggregate(context, bytes, digest) do
    with {:ok, _} <- Recovery.inspect_inventory(bytes, digest) do
      with_catalog(context, fn proof ->
        Recovery.verify_aggregate(context.db, bytes, digest, proof)
      end)
    end
  end

  defp with_catalog(context, fun) do
    with {:ok, catalog} <- Recovery.artifact_catalog(context.db),
         {:ok, %{root: root, token: token}} <-
           RootAuthority.request(context.root_owner, context.artifact_dir),
         {:ok, held} <- gates(context, catalog) do
      result =
        with :ok <- namespace(context, catalog),
             do: catalog_proof(context, catalog, root, token, fun)

      Enum.each(held, &settle_gate(context, &1, result))

      result
    end
  catch
    :exit, _ -> {:error, :recovery_effect_unknown}
  end

  defp settle_gate(context, key, {:ok, _}), do: DeviceRootLock.release(context.root_owner, key)
  defp settle_gate(context, key, _), do: DeviceRootLock.poison(context.root_owner, key)

  defp gates(context, catalog) do
    keys =
      for acquisition <- catalog.acquisitions,
          name <- Map.keys(acquisition.descriptors),
          do: {acquisition.id, name}

    Enum.reduce_while(Enum.sort(keys), {:ok, []}, fn {id, name} = key, {:ok, held} ->
      case DeviceRootLock.gate(context.root_owner, {id, name}) do
        :ok ->
          {:cont, {:ok, [key | held]}}

        error ->
          Enum.each(held, &DeviceRootLock.release(context.root_owner, &1))
          {:halt, error}
      end
    end)
  end

  defp prefixes(context, attempts) do
    Enum.reduce_while(attempts, {:ok, []}, fn attempt, {:ok, found} ->
      recover_prefix(context, attempt, found)
    end)
  end

  defp manifests(context, entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, found} ->
      with {:ok, bytes} <-
             AcquisitionManifest.read_manifest(context, entry.acquisition, entry.digest),
           true <- CanonicalJSON.encode(entry.body) == bytes do
        {:cont, {:ok, Map.put(found, entry.acquisition, bytes)}}
      else
        _ -> {:halt, {:error, :unaccounted_manifest}}
      end
    end)
  end

  # This scan catches journals/manifest directories that exist after the restored
  # SQL cut point. A coherent older DB cannot make those effects disappear.
  @doc false
  def namespace(context, catalog) do
    base = Path.join(context.artifact_dir, "acquisitions-v4")
    known = Map.new(catalog.acquisitions, &{&1.artifact_key, &1})

    with {:ok, root_entries} <- File.ls(context.artifact_dir),
         true <-
           Enum.all?(
             root_entries,
             &(&1 in ["deployment-v4.json", "capture-service.lock", "acquisitions-v4"])
           ),
         {:ok, entries} <- children(base) do
      Enum.reduce_while(entries, :ok, fn entry, :ok ->
        namespace_acquisition(context, base, entry, known[entry], catalog)
      end)
    else
      false -> {:error, :unaccounted_root_artifacts}
      error -> error
    end
  end

  defp namespace_acquisition(_, _, _, nil, _),
    do: {:halt, {:error, :unaccounted_acquisition_artifacts}}

  defp namespace_acquisition(context, base, entry, acquisition, catalog) do
    path = Path.join(base, entry)

    with :ok <- DeviceRootLock.trusted_path(path), {:ok, files} <- children(path) do
      result =
        Enum.reduce_while(files, :ok, fn file, :ok ->
          namespace_file(context, path, file, acquisition, catalog)
        end)

      if result == :ok, do: {:cont, :ok}, else: {:halt, result}
    else
      _ -> {:halt, {:error, :untrusted_artifact_inventory}}
    end
  end

  defp namespace_file(context, path, file, acquisition, catalog) do
    cond do
      Map.has_key?(acquisition.descriptors, file) ->
        namespace_stream(path, file, acquisition, catalog)

      Regex.match?(~r/\A[0-9a-f]{64}\.manifest\.mej1\z/, file) ->
        namespace_manifest(context, path, file, acquisition, catalog)

      Regex.match?(~r/\A[0-9a-f]{64}\.manifest\.mej1\.tmp-[A-Za-z0-9_-]{1,96}\z/, file) and
          Enum.any?(catalog.frozen, &(&1.acquisition == acquisition.id)) ->
        case File.lstat(Path.join(path, file)) do
          {:ok, %{type: :regular, size: size}} when size <= 67_108_864 -> {:cont, :ok}
          _ -> {:halt, {:error, :unaccounted_manifest}}
        end

      true ->
        {:halt, {:error, :unaccounted_acquisition_artifacts}}
    end
  end

  defp namespace_manifest(context, path, file, acquisition, catalog) do
    digest = binary_part(file, 0, 64)
    promoted = Enum.find(catalog.manifests, &(&1.acquisition == acquisition.id))
    frozen = Enum.find(catalog.frozen, &(&1.acquisition == acquisition.id))

    cond do
      promoted && promoted.digest == digest -> {:cont, :ok}
      promoted -> {:halt, {:error, :unaccounted_manifest}}
      frozen -> validate_candidate(context, path, file, acquisition, frozen)
      true -> {:halt, {:error, :unaccounted_manifest}}
    end
  end

  # An unpromoted digest file is recognized only by its exact immutable snapshot.
  # Normal finalization independently verifies streams and compares deterministic bytes before reuse.
  defp validate_candidate(context, path, file, acquisition, frozen) do
    digest = binary_part(file, 0, 64)

    with true <-
           Path.join(path, file) ==
             AcquisitionManifest.manifest_path(context, acquisition.id, digest),
         {:ok, bytes} <- AcquisitionManifest.read_manifest(context, acquisition.id, digest),
         {:ok, manifest} <-
           CanonicalJSON.decode(bytes, CanonicalJSON.limits(67_108_864, 32_000_000)),
         true <- CanonicalJSON.encode(manifest) == bytes,
         true <-
           manifest["schema"] == "medfabric.acquisition-manifest.v4" and
             manifest["acquisition"] == acquisition.id and
             manifest["freeze_id"] == frozen.freeze_id and
             manifest["frozen_digest"] == frozen.digest,
         true <- MedEx.Serialization.sha256(frozen.bytes) == frozen.digest,
         :ok <- AcquisitionManifest.verify_candidate(context, frozen, bytes) do
      {:cont, :ok}
    else
      _ -> {:halt, {:error, :unaccounted_manifest}}
    end
  end

  defp namespace_stream(path, file, acquisition, catalog) do
    stream_dir = Path.join(path, file)

    allowed =
      for a <- catalog.attempts, a.acquisition == acquisition.id and a.stream == file, do: a.fence

    with :ok <- DeviceRootLock.trusted_path(stream_dir),
         {:ok, fences} <- children(stream_dir),
         true <- Enum.all?(fences, &(&1 in allowed)) do
      {:cont, :ok}
    else
      _ -> {:halt, {:error, :unaccounted_stream_artifacts}}
    end
  end

  defp children(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, []}

      {:ok, %{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} when length(names) <= 100_000 -> {:ok, Enum.sort(names)}
          _ -> {:error, :artifact_inventory_capacity}
        end

      _ ->
        {:error, :untrusted_artifact_inventory}
    end
  end

  defp validate_projection(context, proof) do
    with {:ok, catalog} <- Recovery.artifact_catalog(context.db) do
      expected = Enum.sort_by(Enum.reject(catalog.attempts, &is_nil(&1.receipt)), & &1.fence)
      found = Enum.sort_by(proof.prefixes, & &1.fence)

      if length(expected) == length(found) and
           Enum.all?(Enum.zip(expected, found), &same_projected_prefix?/1),
         do: :ok,
         else: {:error, :artifact_catalog_changed}
    end
  end

  defp same_projected_prefix?({attempt, prefix}) do
    attempt.fence == prefix.fence and Receipt.exact_prefix?(attempt.receipt, prefix.receipt) and
      (attempt.state != "terminal" or
         (prefix.sealed and attempt.index_digest == prefix.index_digest))
  end

  defp catalog_proof(context, catalog, root, token, fun) do
    with {:ok, prefixes} <- prefixes(context, catalog.attempts),
         {:ok, manifests} <- manifests(context, catalog.manifests) do
      proof = %{
        root: root,
        root_owner: context.root_owner,
        root_token: token,
        prefixes: prefixes,
        manifests: manifests
      }

      fun.(proof)
    end
  catch
    :exit, _ -> {:error, :recovery_effect_unknown}
  end

  defp recover_known_prefix(context, attempt, found, dir) do
    with {:ok, spec} <- Serialization.stream_spec(attempt.descriptor),
         {:ok, known} <- Receipt.parse(attempt.receipt),
         {:ok, prefix} <-
           Storage.recover(dir,
             stream: spec,
             fence: attempt.fence,
             known_receipt: known,
             root_owner: context.root_owner
           ),
         true <-
           Receipt.exact_prefix?(known, prefix.receipt) and
             (attempt.state != "terminal" or
                (prefix.sealed and prefix.index_digest == attempt.index_digest)) do
      {:cont, {:ok, [prefix | found]}}
    else
      _ -> {:halt, {:error, :unaccounted_artifact_prefix}}
    end
  end

  @doc "Validate only a known unpublished reservation's bounded safe namespace; its files are retained and never treated as source evidence."
  def unpublished_preparation(dir) do
    case File.lstat(dir) do
      {:error, :enoent} ->
        :ok

      {:ok, %{type: :directory}} ->
        validate_unpublished_directory(dir)

      _ ->
        {:error, :untrusted_preparation}
    end
  end

  defp validate_unpublished_directory(dir) do
    with :ok <- DeviceRootLock.trusted_path(dir),
         {:ok, files} <- File.ls(dir),
         true <- length(files) <= 120_000 do
      Enum.reduce_while(files, :ok, fn name, :ok ->
        validate_unpublished_file(Path.join(dir, name))
      end)
    else
      _ -> {:error, :untrusted_preparation}
    end
  end

  defp validate_unpublished_file(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size <= 67_108_864 -> {:cont, :ok}
      _ -> {:halt, {:error, :untrusted_preparation}}
    end
  end

  defp recover_prefix(context, attempt, found) do
    dir =
      AcquisitionManifest.attempt_dir(
        context,
        attempt.acquisition,
        attempt.stream,
        attempt.fence
      )

    if is_nil(attempt.receipt) do
      result =
        with {:ok, spec} <- Serialization.stream_spec(attempt.descriptor),
             {:error, absence} when absence in [:enoent, :missing_identity] <-
               Storage.recover(dir,
                 stream: spec,
                 fence: attempt.fence,
                 root_owner: context.root_owner,
                 timeout: 30_000
               ),
             do: unpublished_preparation(dir)

      if result == :ok, do: {:cont, {:ok, found}}, else: {:halt, result}
    else
      recover_known_prefix(context, attempt, found, dir)
    end
  end
end
