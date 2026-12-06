defmodule MedFabric.Exam.DeviceRootLock.Filesystem do
  @moduledoc false
  import Bitwise
  alias MedEx.Storage.{EffectiveUID, RootAuthority}

  # Charge allocated chunk blocks plus every retained directory entry.
  # Measurement never deletes evidence to manufacture quota headroom.
  def allocation(root) do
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

  def ensure_lock_file(root, uid) do
    path = Path.join(root, "capture-service.lock")

    result =
      case File.lstat(path) do
        {:error, :enoent} ->
          create_lock_file(path)

        {:ok, _} ->
          :ok

        _ ->
          {:error, :untrusted_lock_file}
      end

    with :ok <- result,
         {:ok, identity} <- secure_file_identity(path, uid),
         :ok <- MedEx.Storage.File.sync_directory(root),
         do: {:ok, identity}
  end

  defp create_lock_file(path) do
    case :file.open(path, [:write, :raw, :binary, :exclusive]) do
      {:ok, fd} ->
        result = with :ok <- File.chmod(path, 0o600), do: :file.sync(fd)

        case :file.close(fd) do
          :ok -> result
          _ -> System.halt(1)
        end

      {:error, :eexist} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  def secure_file_identity(path, uid) do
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

  def trusted_path(path, uid) do
    components = Path.split(Path.expand(path))
    paths = Enum.scan(components, &Path.join(&2, &1))

    if Enum.all?(paths, &trusted_component?(&1, Path.expand(path), uid)),
      do: :ok,
      else: {:error, :untrusted_artifact_root}
  end

  def root_identity(path) do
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

  # Called only after exclusive flock acquisition. A marker cannot be minted
  # by a mere capability check or by a contender before it owns the lock.
  def identity(root, uuid, uid) do
    path = Path.join(root, "deployment-v4.json")
    bytes = identity_bytes(uuid)

    case File.lstat(path) do
      {:error, :enoent} ->
        if File.ls(root) == {:ok, ["capture-service.lock"]} do
          MedEx.Storage.File.install_immutable(root, Path.basename(path), bytes,
            namespace: :manifest,
            max_bytes: 1024
          )
        else
          {:error, :unmarked_artifact_namespace}
        end

      {:ok, _} ->
        with :ok <- verify_identity(root, uuid, uid) do
          MedEx.Storage.File.install_immutable(root, Path.basename(path), bytes,
            namespace: :manifest,
            max_bytes: 1024
          )
        end

      _ ->
        {:error, :artifact_identity_mismatch}
    end
  end

  def verify_identity(root, uuid, uid) do
    path = Path.join(root, "deployment-v4.json")
    bytes = identity_bytes(uuid)

    with {:ok, _} <- secure_file_identity(path, uid),
         {:ok, ^bytes, _} <- MedEx.Storage.File.read_bounded_regular_file(path, 1024) do
      :ok
    else
      _ -> {:error, :artifact_identity_mismatch}
    end
  end

  defp identity_bytes(uuid),
    do: MedEx.CanonicalJSON.encode(%{"revision" => "4", "deployment_uuid" => uuid})
end
