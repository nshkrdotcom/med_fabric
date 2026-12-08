defmodule MedFabric.Exam.AcquisitionRecovery do
  @moduledoc "Offline verification of an already blocked namespace using actual journals, manifests and semantic inventory. Verification alone never resumes service."
  alias MedEx.{CanonicalJSON, Receipt, Serialization}
  alias MedEx.Storage.EffectiveUID
  alias MedEx.Storage.File, as: Storage
  alias MedEx.Storage.RootAuthority

  alias MedFabric.Exam.{
    AcquisitionIngress,
    AcquisitionManifest,
    AcquisitionWorkflow,
    Context,
    DeviceRootLock,
    LogPrivacy
  }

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

    with {:ok, root_entries} <- ls_entries(context.artifact_dir),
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
        {:ok, false} -> {:halt, {:error, :unaccounted_acquisition_artifacts}}
        {:error, _} = error -> {:halt, error}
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
         do: verify_startup_frozen(context, catalog, installed)
  end

  defp reconcile_startup_attempts(context, catalog) do
    catalog.acquisitions
    |> Enum.reject(&(&1.state == "sealed"))
    |> Enum.reduce_while(:ok, fn acquisition, :ok ->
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

  defp try_s1_sealed_stream(context, spec, entries) do
    {receipt_entries, unpublished} = Enum.split_with(entries, &(not is_nil(&1.receipt)))

    with [%{state: "terminal", index_digest: digest} = attempt]
         when is_binary(digest) <- receipt_entries,
         :ok <- verify_unpublished_siblings(context, unpublished),
         dir =
           AcquisitionManifest.attempt_dir(
             context,
             attempt.acquisition,
             attempt.stream,
             attempt.fence
           ),
         {:ok, known} <- Receipt.parse(attempt.receipt),
         expected = %{
           stream_id: spec.stream_id,
           source_epoch: spec.source_epoch,
           descriptor_ref: spec.descriptor_ref,
           fence: attempt.fence,
           journal_id: known.journal_id,
           index_digest: digest,
           root_owner: context.root_owner
         },
         {:ok, verified_index} <-
           Storage.read_verified_index(dir, digest, expected, 268_435_456) do
      inspect_sealed_stream(context, dir, verified_index, known)
    else
      [] -> :ineligible
      [_, _ | _] -> :ineligible
      [%{state: _}] -> :ineligible
      {:error, :unverified_index} -> {:error, :unaccounted_artifact_prefix}
      {:error, _} = error -> error
    end
  end

  defp inspect_sealed_stream(context, dir, verified_index, known) do
    if verified_index.index.predecessor == nil and
         verified_index.index.terminal in [:finished, :interrupted] do
      with :ok <- Storage.inspect_sealed_layout(dir, verified_index, known, context.root_owner),
           do: {:ok, {verified_index, known}}
    else
      :ineligible
    end
  end

  defp verify_unpublished_siblings(context, unpublished) do
    Enum.reduce_while(unpublished, :ok, fn attempt, :ok ->
      dir =
        AcquisitionManifest.attempt_dir(
          context,
          attempt.acquisition,
          attempt.stream,
          attempt.fence
        )

      with {:ok, spec} <- Serialization.stream_spec(attempt.descriptor),
           {:error, absence} when absence in [:enoent, :missing_identity] <-
             Storage.recover(dir,
               stream: spec,
               fence: attempt.fence,
               root_owner: context.root_owner,
               timeout: 30_000
             ),
           :ok <- unpublished_preparation(dir) do
        {:cont, :ok}
      else
        {:ok, _} -> {:halt, {:error, :unaccounted_artifact_prefix}}
        error -> {:halt, error}
      end
    end)
  end

  defp verify_startup_frozen(context, catalog, installed) do
    frozen = Map.new(catalog.frozen, &{&1.acquisition, &1})
    sealed_ids = MapSet.new(for a <- catalog.acquisitions, a.state == "sealed", do: a.id)

    with true <- MapSet.subset?(sealed_ids, MapSet.new(Map.keys(installed))),
         :ok <- verify_frozen_digests(catalog.frozen) do
      verify_entries(installed, fn entry ->
        verify_startup_entry(context, catalog, frozen, sealed_ids, entry)
      end)
    else
      false -> {:error, :unaccounted_manifest}
      error -> error
    end
  end

  defp verify_startup_entry(context, catalog, frozen, sealed_ids, {id, bytes}) do
    if MapSet.member?(sealed_ids, id) do
      acquisition = Enum.find(catalog.acquisitions, &(&1.id == id))
      attempts = Enum.filter(catalog.attempts, &(&1.acquisition == id))

      with {:ok, held} <- gates(context, %{acquisitions: [acquisition]}) do
        result = verify_sealed_startup_entry(context, acquisition, attempts, frozen, {id, bytes})

        finish_startup_read(context, held, result)
      end
    else
      verify_frozen_manifest(context, frozen, {id, bytes})
    end
  end

  defp finish_startup_read(context, held, result) do
    outcome = if result == :ok, do: {:ok, :verified}, else: result

    case unwind_gates(context, held, read_gate_release?(outcome)) do
      :ok -> result
      error -> error
    end
  end

  defp verify_sealed_startup_entry(context, acquisition, attempts, frozen, {id, bytes}) do
    case sealed_layout_proof(context, acquisition, attempts) do
      {:ok, proofs} ->
        verify_frozen_manifest(context, frozen, {id, bytes}, {:layout, proofs})

      :ineligible ->
        with {:ok, _} <- prefixes(context, attempts),
             do: verify_frozen_manifest(context, frozen, {id, bytes})

      {:error, _} = error ->
        error
    end
  end

  defp sealed_layout_proof(_context, %{descriptors: descriptors}, _attempts)
       when map_size(descriptors) == 0,
       do: :ineligible

  defp sealed_layout_proof(context, acquisition, attempts) do
    Enum.reduce_while(Enum.sort(acquisition.descriptors), {:ok, %{}}, fn {name, descriptor},
                                                                         status ->
      entries = Enum.filter(attempts, &(&1.stream == name))

      result =
        with {:ok, spec} <- Serialization.stream_spec(descriptor),
             do: try_s1_sealed_stream(context, spec, entries)

      case {status, result} do
        {{:ok, proofs}, {:ok, proof}} -> {:cont, {:ok, Map.put(proofs, name, proof)}}
        {_, :ineligible} -> {:cont, :ineligible}
        {:ineligible, {:ok, _}} -> {:cont, :ineligible}
        {_, {:error, _} = error} -> {:halt, error}
        _ -> {:halt, {:error, :unaccounted_artifact_prefix}}
      end
    end)
  end

  @doc "Bounded post-readiness async read-only scrub of one sealed acquisition page."
  def scrub_next(context, cursor) do
    case AcquisitionWorkflow.with_read_admission(context, fn ->
           scrub_admitted(context, cursor)
         end) do
      {:error, reason} -> {:transient, reason}
      result -> result
    end
  end

  defp scrub_admitted(context, cursor) do
    case Recovery.artifact_catalog_page(Context.reads(context), :startup, cursor) do
      {:ok, :end} ->
        :end

      {:ok, {key, catalog}} when key > cursor ->
        if Enum.all?(catalog.acquisitions, &(&1.state == "sealed")) do
          scrub_catalog_page(context, key, catalog)
        else
          {:next, key, :ineligible}
        end

      {:ok, _} ->
        {:transient, :invalid_artifact_page}

      {:error, reason} ->
        {:transient, reason}
    end
  end

  defp scrub_catalog_page(context, key, catalog) do
    case gates(context, catalog) do
      {:ok, held} ->
        result =
          with {:ok, recovered} <- prefixes(context, catalog.attempts),
               true <- Enum.all?(recovered, &(&1.provenance[:scope] == :full_journal)),
               {:ok, installed} <- manifests(context, catalog.manifests),
               :ok <- verify_frozen(context, catalog, installed) do
            {:ok, :verified}
          else
            {:error, _} = error -> error
            _ -> {:error, :unaccounted_artifact_prefix}
          end

        case unwind_gates(context, held, read_gate_release?(result)) do
          :ok -> scrub_result(key, result)
          _ -> {:transient, :gate_cleanup_unknown}
        end

      {:error, reason}
      when reason in [:effect_in_flight, :root_maintenance, :verification_deadline] ->
        # gates/2 returns the original refusal only after all previously
        # acquired gates have been released. This known key can be retried
        # next pass without starving later sealed acquisitions.
        {:next, key, {:refused, reason}}

      {:error, reason} ->
        {:transient, reason}
    end
  end

  defp scrub_result(key, {:ok, :verified}), do: {:next, key, :verified}
  defp scrub_result(key, {:error, reason}), do: classify_scrub_error(key, reason)

  defp classify_scrub_error(_key, reason)
       when reason in [
              :unaccounted_artifact_prefix,
              :unaccounted_manifest,
              :frozen_manifest_mismatch,
              :unaccounted_root_artifacts,
              :unaccounted_acquisition_artifacts,
              :unaccounted_stream_artifacts,
              :untrusted_preparation
            ],
       do: {:contradiction, reason}

  defp classify_scrub_error(key, {:read_failed, _} = reason),
    do: {:next, key, {:refused, reason}}

  defp classify_scrub_error(_key, reason), do: {:transient, reason}

  @doc false
  def startup_admission(context) do
    case startup(context) do
      {:error, reason} = error ->
        case classify_scrub_error(nil, reason) do
          {:contradiction, ^reason} -> inhibit_on_contradiction!(context, reason)
          _ -> error
        end

      :ok ->
        :ok
    end
  end

  @doc "Durably block admissions and stop the service with EX_CONFIG (78) on confirmed integrity contradiction."
  @spec inhibit_on_contradiction!(map(), term()) :: no_return()
  def inhibit_on_contradiction!(context, reason) do
    outcome =
      try do
        with {:ok, uuid} <- GenServer.call(context.root_owner, :deployment_identity, 1_000) do
          db = Context.urgent(context)

          case Recovery.block_integrity(db, uuid) do
            {:ok, %{deployment_uuid: ^uuid}} -> Recovery.confirm_integrity_blocked(db, uuid)
            {:error, :commit_unknown} -> Recovery.confirm_integrity_blocked(db, uuid)
            error -> error
          end
        end
      rescue
        _ -> {:error, :inhibit_unconfirmed}
      catch
        :exit, _ -> {:error, :inhibit_unconfirmed}
      end

    case outcome do
      {:ok, :ok} -> LogPrivacy.failure("integrity_contradiction_inhibit", reason)
      _ -> LogPrivacy.failure("integrity_contradiction_inhibit_unconfirmed", reason)
    end

    System.halt(78)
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

  @doc "Verify inventory and scalar cut identity; refuse restore without custody-verified native backup and WAL ancestry proof."
  def reconcile_file(context, inventory_path, backup_cut_path) do
    with {:ok, backup_cut} <- Recovery.parse_backup_cut(backup_cut_path),
         {:ok, digest} <- verify_inventory_file(context, inventory_path) do
      Recovery.reconcile_offline(context.db, digest, backup_cut)
    end
  end

  @doc "Block and verify a semantic inventory without releasing target or root custody."
  def block_inventory(context, maintenance, path) do
    with :ok <- inventory_path(context, path),
         :ok <- block_inventory_target(context, path),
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

  defp block_inventory_target(context, path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %{type: :regular}} ->
        # A prior publication can be retried only under already-established
        # exclusion and blocked identity. Inventory.write compares exact frames.
        case Recovery.offline_identity(context.db) do
          {:ok, _} -> :ok
          error -> error
        end

      {:ok, _} ->
        {:error, :untrusted_inventory_file}

      {:error, reason} ->
        {:error, {:read_failed, reason}}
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
      cleanup = unwind_gates(context, held, read_gate_release?(result))

      case {result, cleanup == :ok} do
        {{:ok, :verified}, true} -> :ok
        {{:error, _} = error, _} -> error
        _ -> {:error, :offline_cleanup_unproved}
      end
    end
  end

  defp verify_frozen(context, catalog, installed) do
    frozen = Map.new(catalog.frozen, &{&1.acquisition, &1})

    with :ok <- verify_frozen_digests(catalog.frozen) do
      verify_entries(installed, fn entry ->
        verify_frozen_manifest(context, frozen, entry)
      end)
    end
  end

  defp verify_frozen_digests(entries) do
    if Enum.all?(entries, &(Serialization.sha256(&1.bytes) == &1.digest)),
      do: :ok,
      else: {:error, :frozen_manifest_mismatch}
  end

  defp verify_entries(entries, verify) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case verify.(entry) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp verify_frozen_manifest(context, frozen, {id, bytes}, operation \\ :read) do
    case frozen[id] do
      nil ->
        {:error, :frozen_manifest_mismatch}

      entry ->
        case AcquisitionManifest.verify_candidate(context, entry, bytes, operation) do
          :ok -> :ok
          {:error, :unaccounted_manifest} -> {:error, :frozen_manifest_mismatch}
          {:error, _} = error -> error
        end
    end
  end

  defp read_gate_release?({:ok, _}), do: true
  defp read_gate_release?({:error, {:unknown, _}}), do: false
  defp read_gate_release?({:error, _}), do: true

  defp unwind_gates(context, held, release?) do
    Enum.reduce(held, :ok, fn key, status ->
      case finish_read_gate(context.root_owner, key, release?) do
        :ok -> status
        _ -> {:error, :gate_cleanup_unknown}
      end
    end)
  end

  # One failed acknowledgement must not suppress cleanup of the other exact
  # acquired gates. The overall result remains unknown and cannot advance.
  defp finish_read_gate(owner, key, release?) do
    if release?, do: DeviceRootLock.release(owner, key), else: DeviceRootLock.poison(owner, key)
  catch
    :exit, _ -> {:error, :gate_cleanup_unknown}
  end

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
          {:halt, unwind_failed_acquire(context, held, error)}
      end
    end)
  end

  defp unwind_failed_acquire(context, held, error) do
    case unwind_gates(context, held, true) do
      :ok -> error
      cleanup_error -> cleanup_error
    end
  end

  defp prefixes(context, attempts) do
    Enum.reduce_while(attempts, {:ok, []}, fn attempt, {:ok, found} ->
      recover_prefix(context, attempt, found)
    end)
  end

  defp manifests(context, entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, found} ->
      case AcquisitionManifest.read_manifest(context, entry.acquisition, entry.digest) do
        {:ok, bytes} ->
          collect_manifest(entry, bytes, found)

        {:error, :unsafe_manifest} ->
          {:halt, {:error, :unaccounted_manifest}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  defp collect_manifest(entry, bytes, found) do
    if CanonicalJSON.encode(entry.body) == bytes,
      do: {:cont, {:ok, Map.put(found, entry.acquisition, bytes)}},
      else: {:halt, {:error, :unaccounted_manifest}}
  end

  # This scan catches journals/manifest directories that exist after the restored
  # SQL cut point. A coherent older DB cannot make those effects disappear.
  @doc false
  def namespace(context, catalog) do
    base = Path.join(context.artifact_dir, "acquisitions-v4")
    known = Map.new(catalog.acquisitions, &{&1.artifact_key, &1})

    with {:ok, root_entries} <- ls_entries(context.artifact_dir),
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
      {:error, reason} when reason == :artifact_inventory_capacity or is_tuple(reason) ->
        {:halt, {:error, reason}}

      _ ->
        {:halt, {:error, :untrusted_artifact_inventory}}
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
        namespace_temporary_manifest(Path.join(path, file))

      true ->
        {:halt, {:error, :unaccounted_acquisition_artifacts}}
    end
  end

  defp namespace_temporary_manifest(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size <= 67_108_864 -> {:cont, :ok}
      {:ok, %{type: :regular}} -> {:halt, {:error, :artifact_inventory_capacity}}
      {:error, reason} -> {:halt, {:error, {:read_failed, reason}}}
      _ -> {:halt, {:error, :unaccounted_manifest}}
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
           CanonicalJSON.decode_evidence(bytes, CanonicalJSON.limits(67_108_864, 32_000_000)),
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
      {:error, reason} when reason in [:unsafe_manifest, :invalid_mej1] ->
        {:halt, {:error, :unaccounted_manifest}}

      {:error, _} = error ->
        {:halt, error}

      _ ->
        {:halt, {:error, :unaccounted_manifest}}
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
      {:error, reason} when reason == :artifact_inventory_capacity or is_tuple(reason) ->
        {:halt, {:error, reason}}

      {:error, :untrusted_artifact_root} ->
        {:halt, {:error, :untrusted_artifact_inventory}}

      _ ->
        {:halt, {:error, :unaccounted_stream_artifacts}}
    end
  end

  defp ls_entries(path) do
    case File.ls(path) do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  defp children(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, []}

      {:ok, %{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} when length(names) <= 100_000 -> {:ok, Enum.sort(names)}
          {:ok, _} -> {:error, :artifact_inventory_capacity}
          {:error, reason} -> {:error, {:read_failed, reason}}
        end

      {:ok, _} ->
        {:error, :untrusted_artifact_inventory}

      {:error, reason} ->
        {:error, {:read_failed, reason}}
    end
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
      {:error, {kind, _}} = error when kind in [:read_failed, :unknown] ->
        {:halt, error}

      {:error, reason}
      when reason in [
             :root_ownership_lost,
             :root_owner_required,
             :writer_active,
             :root_owner_unavailable,
             :root_scope_unavailable,
             :change_stamp_unavailable,
             :artifact_inventory_capacity,
             :mej1_capacity,
             :root_entry_capacity
           ] ->
        {:halt, {:error, reason}}

      _ ->
        {:halt, {:error, :unaccounted_artifact_prefix}}
    end
  end

  @doc "Validate only a known unpublished reservation's bounded safe namespace; its files are retained and never treated as source evidence."
  def unpublished_preparation(dir) do
    case File.lstat(dir) do
      {:error, :enoent} ->
        :ok

      {:ok, %{type: :directory}} ->
        validate_unpublished_directory(dir)

      {:error, reason} ->
        {:error, {:read_failed, reason}}

      _ ->
        {:error, :untrusted_preparation}
    end
  end

  defp validate_unpublished_directory(dir) do
    with :ok <- DeviceRootLock.trusted_path(dir),
         {:ok, files} <- ls_entries(dir),
         true <- length(files) <= 120_000 do
      Enum.reduce_while(files, :ok, fn name, :ok ->
        validate_unpublished_file(Path.join(dir, name))
      end)
    else
      {:error, {:read_failed, _}} = error -> error
      false -> {:error, :artifact_inventory_capacity}
      _ -> {:error, :untrusted_preparation}
    end
  end

  defp validate_unpublished_file(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size <= 67_108_864 -> {:cont, :ok}
      {:ok, %{type: :regular}} -> {:halt, {:error, :artifact_inventory_capacity}}
      {:error, reason} -> {:halt, {:error, {:read_failed, reason}}}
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
