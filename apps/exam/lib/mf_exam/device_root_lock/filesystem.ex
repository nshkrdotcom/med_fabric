defmodule MedFabric.Exam.DeviceRootLock.Filesystem do
  @moduledoc false
  import Bitwise
  alias MedEx.Storage.{EffectiveUID, RootAuthority, RootLock}

  # Charge allocated chunk blocks plus every retained directory entry.
  # Measurement never deletes evidence to manufacture quota headroom.
  def allocation(root, deadline) do
    with :ok <- before_deadline(deadline),
         {output, 0} <-
           System.cmd("du", ["--summarize", "--block-size=1", "--", root], stderr_to_stdout: true),
         :ok <- before_deadline(deadline),
         {bytes, _} <- Integer.parse(output),
         {:ok, entries} <- entry_count(root, 4_000_000, deadline),
         :ok <- before_deadline(deadline) do
      {:ok, bytes, entries}
    else
      {:error, _} = error -> error
      _ -> {:error, :root_allocation_unknown}
    end
  end

  defp before_deadline(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :admission_expired}
  end

  defp entry_count(path, remaining, deadline) when remaining > 0 do
    with :ok <- before_deadline(deadline) do
      case File.lstat(path) do
        {:ok, %{type: :directory}} -> count_directory(path, remaining, deadline)
        {:ok, %{type: :regular}} -> {:ok, 1}
        {:error, reason} -> {:error, {:read_failed, reason}}
        _ -> {:error, :untrusted_artifact_inventory}
      end
    end
  end

  defp entry_count(_, _, _), do: {:error, :root_entry_capacity}

  defp count_directory(path, remaining, deadline) do
    with :ok <- before_deadline(deadline), {:ok, names} <- File.ls(path) do
      count_entries(path, names, remaining, deadline)
    else
      {:error, :admission_expired} = error -> error
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  defp count_entries(path, names, remaining, deadline) do
    Enum.reduce_while(names, {:ok, 1}, fn name, {:ok, total} ->
      case entry_count(Path.join(path, name), remaining - total, deadline) do
        {:ok, n} -> {:cont, {:ok, total + n}}
        error -> {:halt, error}
      end
    end)
  end

  def ensure_lock_file(root, uid),
    do: RootLock.ensure_file(Path.join(root, "capture-service.lock"), uid)

  def secure_file_identity(path, uid) do
    case File.lstat(path) do
      {:ok, %{type: :regular, uid: ^uid, mode: mode, major_device: device, inode: inode}}
      when (mode &&& 0o022) == 0 ->
        {:ok, {device, inode}}

      {:error, reason} when reason != :enoent ->
        {:error, {:read_failed, reason}}

      _ ->
        {:error, :untrusted_root_file}
    end
  end

  def trusted_path(path) do
    case EffectiveUID.resolve() do
      {:ok, uid} -> trusted_path(path, uid)
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  def trusted_path(path, uid) do
    components = Path.split(Path.expand(path))
    paths = Enum.scan(components, &Path.join(&2, &1))

    Enum.reduce_while(paths, :ok, fn component, :ok ->
      case trusted_component(component, Path.expand(path), uid) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def root_identity(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory, major_device: device, inode: inode}} -> {:ok, {device, inode}}
      {:error, reason} when reason != :enoent -> {:error, {:read_failed, reason}}
      _ -> {:error, :untrusted_artifact_root}
    end
  end

  defp trusted_component(p, path, uid) do
    role = if p == path, do: :private, else: :ancestor

    case File.lstat(p) do
      {:ok, stat} ->
        if RootAuthority.trusted_directory_stat?(stat, uid, role),
          do: :ok,
          else: {:error, :untrusted_artifact_root}

      {:error, reason} when reason != :enoent ->
        {:error, {:read_failed, reason}}

      _ ->
        {:error, :untrusted_artifact_root}
    end
  end

  # Called only after exclusive flock acquisition. A marker cannot be minted
  # by a mere capability check or by a contender before it owns the lock.
  def identity(root, uuid, uid) do
    path = Path.join(root, "deployment-v4.json")
    bytes = identity_bytes(uuid)

    case File.lstat(path) do
      {:error, :enoent} ->
        case File.ls(root) do
          {:ok, ["capture-service.lock"]} ->
            MedEx.Storage.File.install_immutable(root, Path.basename(path), bytes,
              namespace: :manifest,
              max_bytes: 1024
            )

          {:error, reason} ->
            {:error, {:read_failed, reason}}

          _ ->
            {:error, :unmarked_artifact_namespace}
        end

      {:ok, _} ->
        with :ok <- verify_identity(root, uuid, uid) do
          MedEx.Storage.File.install_immutable(root, Path.basename(path), bytes,
            namespace: :manifest,
            max_bytes: 1024
          )
        end

      {:error, reason} ->
        {:error, {:read_failed, reason}}
    end
  end

  def verify_identity(root, uuid, uid) do
    path = Path.join(root, "deployment-v4.json")
    bytes = identity_bytes(uuid)

    with {:ok, _} <- secure_file_identity(path, uid),
         {:ok, ^bytes, _} <- MedEx.Storage.File.read_bounded_regular_file(path, 1024) do
      :ok
    else
      {:error, {:read_failed, _}} = error -> error
      _ -> {:error, :artifact_identity_mismatch}
    end
  end

  defp identity_bytes(uuid),
    do: MedEx.CanonicalJSON.encode(%{"revision" => "4", "deployment_uuid" => uuid})
end
