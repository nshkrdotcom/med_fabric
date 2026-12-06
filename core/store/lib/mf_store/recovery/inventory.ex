defmodule MedFabric.Store.Recovery.Inventory do
  @moduledoc """
  Bounded framed semantic authority inventory under exclusive offline SQL custody.
  This verifies exact semantic rows; it is not native backup-cut authorization
  and cannot mark a deployment current.
  """
  import Bitwise
  alias MedEx.CanonicalJSON
  alias MedEx.Storage.{EffectiveUID, File, RootAuthority}
  alias MedFabric.Store.Recovery

  @magic "MFRI4\n"
  @frame_limit 16_384

  @doc "Install an immutable semantic inventory; require blocked, exclusive database custody."
  def write(db, path) do
    with :ok <- private_path(path),
         {:ok, identity} <- Recovery.offline_identity(db) do
      temp = path <> ".part-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      header = Map.merge(identity, %{"kind" => "header", "format" => "medfabric.semantic-inventory.v4"})
      producer = fn emit ->
        with :ok <- emit.(header),
             :ok <- Recovery.stream_authority(db, emit),
             {:ok, ^identity} <- Recovery.offline_identity(db) do
          :ok
        else
          {:ok, _} -> {:error, :offline_identity_changed}
          error -> error
        end
      end
      publish(temp, path, producer)
    end
  end

  @doc "Compare every frame in lockstep against current SQL authority; no unblocking."
  def verify(db, path) do
    with :ok <- private_path(path),
         {:ok, identity} <- Recovery.offline_identity(db),
         {:ok, %{type: :regular, uid: uid, mode: mode}} <- Elixir.File.lstat(path),
         {:ok, ^uid} <- EffectiveUID.resolve(),
         true <- band(mode, 0o077) == 0 do
      header = Map.merge(identity, %{"kind" => "header", "format" => "medfabric.semantic-inventory.v4"})
      compare(path, fn emit ->
        with :ok <- emit.(header),
             :ok <- Recovery.stream_authority(db, emit),
             {:ok, ^identity} <- Recovery.offline_identity(db) do
          :ok
        else
          {:ok, _} -> {:error, :offline_identity_changed}
          error -> error
        end
      end)
    else
      _ -> {:error, :inventory_unverified}
    end
  end

  # This small framing interface is shared by the SQL-backed entry points and
  # corruption/fault tests. No total history size or row count is allocated.
  @doc false
  def publish(temp, target, producer) when is_function(producer, 1) do
    case :file.open(temp, [:write, :raw, :binary, :exclusive]) do
      {:ok, fd} ->
        result = checked_file(fd, fn ->
          with :ok <- Elixir.File.chmod(temp, 0o600),
               {:ok, digest} <- transfer(fd, :write, producer),
               :ok <- :file.sync(fd), do: {:ok, digest}
        end)

        case result do
          {:ok, digest} ->
            # Hard-link publication is no-replace; never overwrite a prior cut.
            with :ok <- Elixir.File.ln(temp, target),
                 :ok <- File.sync_directory(Path.dirname(target)),
                 :ok <- Elixir.File.rm(temp),
                 :ok <- File.sync_directory(Path.dirname(target)) do
              {:ok, digest}
            else
              # A link or directory sync could already have taken effect. Keep
              # all evidence and report uncertainty, never an invented success.
              _ -> {:error, :inventory_publication_unknown}
            end
          error -> error
        end
      error -> error
    end
  end

  @doc false
  def compare(path, producer) when is_function(producer, 1) do
    with {:ok, uid} <- EffectiveUID.resolve(),
         {:ok, expected} <- Elixir.File.lstat(path, time: :posix),
         true <- expected.type == :regular and expected.uid == uid and band(expected.mode, 0o077) == 0,
         {:ok, fd} <- :file.open(path, [:read, :raw, :binary]) do
      checked_file(fd, fn ->
        with :ok <- same_file(fd, path, expected),
             {:ok, digest} <- transfer(fd, :read, producer),
             :ok <- same_file(fd, path, expected), do: {:ok, digest}
      end)
    else
      _ -> {:error, :untrusted_inventory_file}
    end
  end

  defp transfer(fd, mode, producer) do
    ref = make_ref()
    Process.put(ref, {:crypto.hash_init(:sha256), 0})
    try do
      with :ok <- exact_io(fd, mode, @magic),
           :ok <- update(ref, @magic, false),
           :ok <- producer.(fn value -> frame(fd, mode, ref, value) end) do
        {hash, count} = Process.get(ref)
        digest = :crypto.hash_final(hash) |> Base.encode16(case: :lower)
        footer = encode_frame(%{"kind" => "footer", "format" => "MFRI4-end", "count" => to_string(count), "sha256" => digest})
        with :ok <- exact_io(fd, mode, footer),
             :ok <- finish(fd, mode), do: {:ok, digest}
      else
        {:error, _} = error -> error
        _ -> {:error, :inventory_producer_unverified}
      end
    after
      Process.delete(ref)
    end
  end

  defp frame(fd, mode, ref, value) do
    bytes = encode_frame(value)
    with :ok <- exact_io(fd, mode, bytes), do: update(ref, bytes, true)
  end

  defp encode_frame(value) do
    body = CanonicalJSON.encode(value)
    if byte_size(body) not in 1..@frame_limit, do: raise(ArgumentError, "inventory_frame_limit")
    <<byte_size(body)::unsigned-big-32, body::binary>>
  end

  defp update(ref, bytes, row?) do
    {hash, count} = Process.get(ref)
    Process.put(ref, {:crypto.hash_update(hash, bytes), count + if(row?, do: 1, else: 0)})
    :ok
  end

  defp exact_io(fd, :write, bytes), do: :file.write(fd, bytes)
  defp exact_io(fd, :read, bytes) do
    case :file.read(fd, byte_size(bytes)) do
      {:ok, ^bytes} -> :ok
      _ -> {:error, :inventory_frame_mismatch}
    end
  end

  defp finish(_, :write), do: :ok
  defp finish(fd, :read) do
    if :file.read(fd, 1) == :eof, do: :ok, else: {:error, :inventory_trailing_data}
  end

  defp checked_file(fd, fun) do
    try do
      fun.()
    after
      case :file.close(fd) do
        :ok -> :ok
        _ -> System.halt(1)
      end
    end
  end

  defp private_path(path) when is_binary(path) do
    with true <- Path.type(path) == :absolute and Path.expand(path) == path,
         {:ok, uid} <- EffectiveUID.resolve(),
         {:ok, %{type: :directory, uid: ^uid, mode: mode}} <- Elixir.File.lstat(Path.dirname(path)),
         true <- band(mode, 0o077) == 0,
         :ok <- trusted_ancestors(Path.dirname(Path.dirname(path)), uid) do
      :ok
    else
      _ -> {:error, :untrusted_inventory_path}
    end
  end
  defp private_path(_), do: {:error, :untrusted_inventory_path}

  defp trusted_ancestors(path, uid) do
    with {:ok, stat} <- Elixir.File.lstat(path),
         true <- RootAuthority.trusted_directory_stat?(stat, uid, :ancestor) do
      parent = Path.dirname(path)
      if parent == path, do: :ok, else: trusted_ancestors(parent, uid)
    else
      _ -> {:error, :untrusted_inventory_path}
    end
  end

  defp same_file(fd, path, expected) do
    fields = [:type, :uid, :gid, :mode, :major_device, :minor_device, :inode, :size, :mtime, :ctime]
    identity = Map.take(expected, fields)
    with {:ok, raw} <- :file.read_file_info(fd, time: :posix),
         ^identity <- Map.take(Elixir.File.Stat.from_record(raw), fields),
         {:ok, current} <- Elixir.File.lstat(path, time: :posix),
         ^identity <- Map.take(current, fields) do
      :ok
    else
      _ -> {:error, :inventory_file_changed}
    end
  end
end
