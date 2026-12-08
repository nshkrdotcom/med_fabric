defmodule MedFabric.Exam.DeviceRootLock.Filesystem do
  @moduledoc false
  import Bitwise
  alias MedEx.Storage.{EffectiveUID, RootAuthority, RootLock}

  # Charge allocated chunk blocks plus every retained directory entry.
  # Measurement never deletes evidence to manufacture quota headroom.
  @entry_limit 4_000_000
  @record_limit 8_192
  @retirement_wait 30_000

  def allocation(owner, root, token, deadline) do
    with :ok <- before_deadline(deadline),
         {:ok, scope} <-
           RootAuthority.begin_consumer(owner, root, %{root: root, token: token}, :read) do
      result =
        with :ok <- before_deadline(deadline),
             {:ok, {_, entries}} <- measure(root, deadline, :entries),
             {:ok, {bytes, 1}} <- measure(root, deadline, :blocks),
             :ok <- before_deadline(deadline) do
          {:ok, bytes, entries}
        else
          {:error, _} = error -> error
          _ -> {:error, :root_allocation_unknown}
        end

      # Both native measurements have delivered their exit status, including
      # refusal paths. Do not release this scope on a mere Port.close.
      :ok = RootAuthority.finish_consumer(owner, scope, :completed)
      result
    end
  end

  defp before_deadline(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :admission_expired}
  end

  defp measure(root, deadline, mode) do
    with :ok <- before_deadline(deadline),
         executable when is_binary(executable) <- System.find_executable("du") do
      # Count every hard-linked name, but charge allocated blocks only once.
      # NUL framing also covers filenames containing tabs or newlines.
      selection = if mode == :entries, do: ["--all", "--count-links"], else: ["--summarize"]
      args = selection ++ ["--block-size=1", "--null", "--", root]

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          :hide,
          args: args,
          env: [{~c"LC_ALL", ~c"C"}]
        ])

      collect(port, root, deadline, mode, <<>>, {nil, 0})
    else
      {:error, _} = error -> error
      _ -> {:error, :root_allocation_unknown}
    end
  end

  defp collect(port, root, deadline, mode, tail, state) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      retire_measurement(port, {:error, :admission_expired})
    else
      receive do
        {^port, {:data, bytes}} ->
          case records(bytes, tail, root, mode, deadline, state) do
            {:ok, next_tail, next_state} ->
              collect(port, root, deadline, mode, next_tail, next_state)

            {:error, _} = error ->
              retire_measurement(port, error)
          end

        {^port, {:exit_status, 0}} ->
          with :ok <- before_deadline(deadline),
               <<>> <- tail,
               {bytes, count} when is_integer(bytes) and count > 0 <- state do
            {:ok, {bytes, count}}
          else
            {:error, _} = error -> error
            _ -> {:error, :root_allocation_unknown}
          end

        {^port, {:exit_status, _}} ->
          {:error, :root_allocation_unknown}
      after
        remaining -> retire_measurement(port, {:error, :admission_expired})
      end
    end
  end

  defp records(bytes, tail, root, mode, deadline, state) do
    with :ok <- before_deadline(deadline) do
      parse_records(bytes, tail, root, mode, deadline, state)
    end
  end

  defp parse_records(bytes, tail, root, mode, deadline, state) do
    case :binary.match(bytes, <<0>>) do
      :nomatch when byte_size(tail) + byte_size(bytes) <= @record_limit ->
        {:ok, tail <> bytes, state}

      {size, 1} when byte_size(tail) + size <= @record_limit ->
        <<record::binary-size(^size), 0, rest::binary>> = bytes

        with {:ok, next} <- record(tail <> record, root, mode, state) do
          records(rest, <<>>, root, mode, deadline, next)
        end

      _ ->
        {:error, :root_allocation_unknown}
    end
  end

  defp record(record, root, mode, {nil, count}) when count < @entry_limit do
    with [number, path] <- :binary.split(record, <<9>>),
         {bytes, ""} when bytes >= 0 <- Integer.parse(number),
         true <- path == root or (mode == :entries and String.starts_with?(path, root <> "/")),
         {:ok, %{type: type}} when type in [:regular, :directory] <- File.lstat(path) do
      {:ok, {if(path == root and type == :directory, do: bytes, else: nil), count + 1}}
    else
      {:error, reason} -> {:error, {:read_failed, reason}}
      _ -> {:error, :untrusted_artifact_inventory}
    end
  end

  defp record(_, _, _, {nil, _}), do: {:error, :root_entry_capacity}
  defp record(_, _, _, _), do: {:error, :root_allocation_unknown}

  defp retire_measurement(port, error) do
    drain_measurement(port, System.monotonic_time(:millisecond) + @retirement_wait)
    error
  end

  defp drain_measurement(port, cutoff) do
    remaining = cutoff - System.monotonic_time(:millisecond)
    if remaining <= 0, do: System.halt(1)

    receive do
      {^port, {:data, _}} -> drain_measurement(port, cutoff)
      {^port, {:exit_status, _}} -> :ok
    after
      remaining -> System.halt(1)
    end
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
