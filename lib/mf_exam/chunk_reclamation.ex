defmodule MedFabric.Exam.ChunkReclamation do
  @moduledoc """
  Bounded fail-closed reclamation of SQL-accounted abandoned attempts
  under the root maintenance claim.
  """
  alias MedEx.{Receipt, Serialization}
  alias MedEx.Storage.File, as: Storage
  alias MedFabric.Exam.{AcquisitionManifest, AcquisitionRecovery, DeviceRootLock}
  alias MedFabric.Store.Recovery
  @attempt_limit 64
  @entry_limit 256

  @doc "The root owner admits this only after reconciliation and with no writers or readers."
  def run(context, token) do
    deadline = System.monotonic_time(:millisecond) + 30_000

    result =
      with true <- DeviceRootLock.maintenance_current?(context.root_owner, token),
           {:ok, catalog} <- Recovery.artifact_catalog(context.db, :maintenance),
           :ok <- AcquisitionRecovery.namespace(context, catalog) do
        if remaining(deadline) > 0,
          do: reclaim_candidates(context, catalog, token, deadline),
          else: {:pre_effect_refusal, :maintenance_deadline}
      end

    case result do
      {:error, :restore_reconciliation_required} ->
        {:pre_effect_refusal, :restore_reconciliation_required}

      {:error, reason}
      when reason in [
             :unaccounted_root_artifacts,
             :unaccounted_acquisition_artifacts,
             :unaccounted_stream_artifacts,
             :unaccounted_manifest,
             :receipt_not_exact,
             :untrusted_artifact_inventory
           ] ->
        {:blocked_integrity, reason}

      {:error, :maintenance_unknown} ->
        {:unknown, :maintenance_unknown}

      {:error, reason} ->
        {:pre_effect_refusal, reason}

      false ->
        {:pre_effect_refusal, :maintenance_owner_required}

      {:ok, count} ->
        {:complete, count}

      other ->
        other
    end
  end

  defp reclaim_candidates(context, catalog, token, deadline) do
    case candidates(catalog, pins(catalog)) do
      [] -> {:ok, 0}
      _ -> reclaim_verified(context, catalog, token, deadline)
    end
  end

  defp reclaim_verified(context, catalog, token, deadline) do
    with {:ok, verified} <- verify_receipt_pins(context, catalog, token, deadline) do
      removable = Enum.take(candidates(catalog, pins(catalog, verified)), @attempt_limit)
      reclaim(context, removable, token, deadline)
    end
  end

  @doc "The explicit SQL and predecessor pin set; disconnected durable receipts remain roots."
  def pins(catalog, verified_pins \\ MapSet.new()) do
    frozen = MapSet.new(Enum.map(catalog.frozen, & &1.acquisition))
    promoted = MapSet.new(Enum.map(catalog.manifests, & &1.acquisition))

    Enum.reduce(catalog.attempts, verified_pins, fn attempt, acc ->
      if not is_nil(attempt.receipt) or not is_nil(attempt.index_digest) or
           not is_nil(Map.get(attempt, :index)) or
           attempt.state not in ["quiescent", "reserved"] or
           MapSet.member?(frozen, attempt.acquisition) or
           MapSet.member?(promoted, attempt.acquisition),
         do: MapSet.put(acc, attempt.fence),
         else: acc
    end)
  end

  def candidates(catalog, pins) do
    Enum.filter(catalog.attempts, fn attempt ->
      attempt.state == "quiescent" and is_nil(attempt.receipt) and
        is_nil(attempt.index_digest) and not MapSet.member?(pins, attempt.fence)
    end)
  end

  defp verify_receipt_pins(context, catalog, token, deadline) do
    Enum.reduce_while(catalog.attempts, {:ok, MapSet.new()}, fn attempt, {:ok, pins} ->
      verify_attempt(context, attempt, token, deadline, pins)
    end)
  end

  defp verify_attempt(_, %{receipt: nil}, _, _, pins), do: {:cont, {:ok, pins}}

  defp verify_attempt(context, attempt, token, deadline, pins) do
    dir = attempt_dir(context, attempt)

    with {:ok, spec} <- Serialization.stream_spec(attempt.descriptor),
         {:ok, known} <- Receipt.parse(attempt.receipt),
         {:ok, prefix} <-
           Storage.recover(dir,
             stream: spec,
             fence: attempt.fence,
             known_receipt: known,
             root_owner: context.root_owner,
             maintenance_claim: token,
             timeout: remaining(deadline)
           ),
         true <- Receipt.exact_prefix?(known, prefix.receipt) do
      ancestors = [prefix.receipt | prefix.provenance.ancestor_receipts]
      {:cont, {:ok, Enum.reduce(ancestors, pins, &MapSet.put(&2, &1.fence))}}
    else
      {:error, {:read_failed, _}} = error ->
        {:halt, error}

      {:error, reason}
      when reason in [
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
        {:halt, {:error, :receipt_not_exact}}
    end
  end

  defp reclaim(context, attempts, token, deadline) do
    Enum.reduce_while(attempts, {:ok, 0}, fn attempt, {:ok, count} ->
      result =
        with true <- DeviceRootLock.maintenance_current?(context.root_owner, token),
             true <- remaining(deadline) > 0,
             do: reclaim_attempt(context, attempt, token, deadline)

      case result do
        :ok -> {:cont, {:ok, count + 1}}
        {:error, :retained} -> {:cont, {:ok, count}}
        false -> {:halt, {:ok, count}}
        error -> {:halt, error}
      end
    end)
  end

  defp reclaim_attempt(context, attempt, token, deadline) do
    dir = attempt_dir(context, attempt)

    with {:ok, true} <- Recovery.reclamation_candidate(context.db, attempt),
         {:ok, spec} <- Serialization.stream_spec(attempt.descriptor),
         {:error, absence} when absence in [:enoent, :missing_identity] <-
           Storage.recover(dir,
             stream: spec,
             fence: attempt.fence,
             root_owner: context.root_owner,
             maintenance_claim: token,
             timeout: remaining(deadline)
           ),
         :ok <- AcquisitionRecovery.unpublished_preparation(dir),
         true <- remaining(deadline) > 0 do
      remove_abandoned(dir, context.root_owner, token)
    else
      _ -> {:error, :retained}
    end
  end

  # Each unlink targets a snapshotted regular file in a known abandoned directory.
  # A crash can leave a shorter unpublished directory; the next maintenance pass
  # repeats the same proof. No clinical evidence is ever a candidate.
  defp remove_abandoned(dir, owner, token) do
    case File.lstat(dir) do
      {:error, :enoent} ->
        :ok

      {:ok, %{type: :directory}} ->
        # Planning failures before the first syscall are known no-effect.
        with :ok <- DeviceRootLock.trusted_path(dir),
             {:ok, names} <- File.ls(dir),
             true <- length(names) <= @entry_limit,
             true <- Enum.all?(names, &safe_unpublished?(dir, &1)) do
          unlink_abandoned(dir, names, owner, token)
        else
          _ -> {:error, :retained}
        end

      _ ->
        {:error, :retained}
    end
  end

  defp unlink_abandoned(dir, names, owner, token) do
    # Mark the actual destructive phase before *any* unlink/rmdir. A
    # timeout or exception after this point cannot become a refusal.
    :ok = DeviceRootLock.maintenance_effect(owner, token)

    with :ok <- unlink_files(dir, Enum.sort(names)),
         :ok <- Storage.sync_directory(dir),
         :ok <- File.rmdir(dir),
         :ok <- Storage.sync_directory(Path.dirname(dir)),
         do: :ok,
         else: (_ -> {:error, :maintenance_unknown})
  end

  defp safe_unpublished?(dir, name) do
    Regex.match?(~r/\A[0-9]{8}\.mec4\z/, name) and
      match?(
        {:ok, %{type: :regular, size: size}} when size <= 16_777_216,
        File.lstat(Path.join(dir, name))
      )
  end

  defp unlink_files(dir, names) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      case File.rm(Path.join(dir, name)) do
        :ok -> {:cont, :ok}
        # An enumerated file disappearing after the destructive boundary is
        # not an acknowledged unlink under this maintenance claim.
        error -> {:halt, error}
      end
    end)
  end

  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp attempt_dir(context, attempt) do
    AcquisitionManifest.attempt_dir(context, attempt.acquisition, attempt.stream, attempt.fence)
  end
end
