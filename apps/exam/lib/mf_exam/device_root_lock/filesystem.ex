defmodule MedFabric.Exam.DeviceRootLock.Filesystem do
  @moduledoc false
  import Bitwise
  alias MedEx.Storage.{EffectiveUID, RootAuthority}

  # Charge allocated chunk blocks plus every retained directory entry.
  # Measurement never deletes evidence to manufacture quota headroom.
  def allocation(root) do
    with {output, 0} <-
           System.cmd("du", ["--summarize", "--block-size=1", "--", root],
             stderr_to_stdout: true
           ),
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
          File.open(path, [:write, :binary, :exclusive], fn io ->
            :ok = File.chmod(path, 0o600)
            :file.sync(io)
          end)
          |> synced(root)

        {:ok, _} ->
          :ok

        _ ->
          {:error, :untrusted_lock_file}
      end

    with :ok <- result, do: secure_file_identity(path, uid)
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

  def identity(root, uuid, uid) do
    path = Path.join(root, "deployment-v4.json")
    bytes = MedEx.CanonicalJSON.encode(%{"revision" => "4", "deployment_uuid" => uuid})

    case File.lstat(path) do
      {:error, :enoent} ->
        initialize_identity(root, path, bytes)

      {:ok, _} ->
        with {:ok, _} <- secure_file_identity(path, uid),
             {:ok, ^bytes} <- File.read(path),
             do: :ok,
             else: (_ -> {:error, :artifact_identity_mismatch})

      _ ->
        {:error, :artifact_identity_mismatch}
    end
  end

  defp synced({:ok, :ok}, root), do: MedEx.Storage.File.sync_directory(root)
  defp synced(error, _), do: error

  defp initialize_identity(root, path, bytes) do
    case File.ls(root) do
      {:ok, []} ->
        File.open(path, [:write, :binary, :exclusive], fn io ->
          :ok = File.chmod(path, 0o600)
          write_identity(io, bytes)
        end)
        |> synced(root)

      _ ->
        {:error, :unmarked_artifact_namespace}
    end
  end

  defp write_identity(io, bytes) do
    :ok = IO.binwrite(io, bytes)
    :file.sync(io)
  end
end
