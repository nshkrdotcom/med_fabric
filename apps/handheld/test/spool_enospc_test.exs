defmodule MedFabric.Handheld.SpoolENOSPCTest do
  # Fills the operator-provided ext4 fault volume to physical ENOSPC.
  use ExUnit.Case, async: false
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{Paired, Spool}
  @moduletag :enospc
  @moduletag timeout: 120_000
  @marker ".med-ex-enospc-fixture.json"

  setup do
    assert :os.type() == {:unix, :linux}
    selected = System.fetch_env!("MED_EX_ENOSPC_ROOT")
    mount = Path.expand(selected)
    assert Path.type(selected) == :absolute
    assert {:ok, %{uid: uid}} = File.stat("/proc/self")
    assert {:ok, %{type: :directory, uid: ^uid, mode: mode}} = File.lstat(mount)
    assert Bitwise.band(mode, 0o022) == 0
    assert {:ok, %{type: :regular, uid: ^uid, size: size}} = File.lstat(Path.join(mount, @marker))
    assert size in 1..4096
    marker = File.read!(Path.join(mount, @marker)) |> JSON.decode!()
    assert Enum.sort(Map.keys(marker)) == Enum.sort(~w(schema mount source max_fill_bytes))
    assert marker["schema"] == "medex.enospc_fixture.v2" and marker["mount"] == mount

    assert is_integer(marker["max_fill_bytes"]) and
             marker["max_fill_bytes"] in 1_048_576..1_073_741_824

    assert is_binary(marker["source"]) and
             Regex.match?(~r/\A\/dev\/loop[0-9]+\z/, marker["source"])

    {json, 0} =
      System.cmd(
        "findmnt",
        ["--json", "--target", mount, "--output", "FSTYPE,SOURCE,TARGET"],
        stderr_to_stdout: true
      )

    assert %{"filesystems" => [%{"fstype" => "ext4", "source" => source, "target" => ^mount}]} =
             JSON.decode!(json)

    assert source == marker["source"]

    {block, 0} =
      System.cmd("stat", ["--file-system", "--format=%S", mount], stderr_to_stdout: true)

    assert String.trim(block) == "4096"
    # Refuse an ordinary or shared filesystem even if someone copied a marker.
    assert Enum.all?(File.ls!(mount), &(&1 in [@marker, "lost+found"]))
    root = Path.join(mount, "handheld-case-#{System.unique_integer([:positive])}")
    filler = Path.join(mount, "handheld-filler-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)

    on_exit(fn ->
      File.rm(filler)
      File.rm_rf!(root)
    end)

    %{root: root, filler: filler, fill_limit: marker["max_fill_bytes"]}
  end

  test "real ENOSPC cannot persist an ACK, reclaim source bytes or advance the source cursor",
       f do
    {_, spec} =
      Paired.sources(%{
        "device" => "fixture",
        "acquisition" => "acq",
        "boot" => "gateway-boot",
        "seed" => 1
      })["audio"]

    {:ok, spool} = Spool.start_link(root: f.root, limit: 4_194_304)
    Process.unlink(spool)
    on_exit(fn -> if Process.alive?(spool), do: GenServer.stop(spool) end)
    :ok = Spool.register(spool, spec)
    initial = receipt(spec, 0, 1)

    binding = %{
      "acquisition" => "acq",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "connection",
      "stream" => "audio",
      "fence" => "fence",
      "journal_id" => "journal"
    }

    reply = %{"type" => "durable", "receipt" => initial, "binding" => binding}
    assert {:ok, _} = Spool.activate(spool, "audio", spec, reply)
    raw = frame(0)
    assert :ok = Spool.put_batch_and_advance(spool, f.root, "audio", [{0, raw, 1, 1}])
    assert :ok = Spool.persist_watermark(spool, "audio")
    before = Spool.watermark(spool, "audio")
    ack_path = Path.join([f.root, "audio", "ack.json"])
    ack_bytes = File.read!(ack_path)
    [batch_path] = Path.wildcard(Path.join([f.root, "audio", "*.batch"]))
    batch_bytes = File.read!(batch_path)
    :ok = exhaust(f)

    # Source capacity refusal happens before installation and retains its cursor.
    assert {:error, :spool_full} =
             Spool.put_batch_and_advance(spool, f.root, "audio", [{1, frame(1), 2, 2}])

    assert Spool.watermark(spool, "audio") == before
    assert Spool.get(spool, "audio", {0, 0}) == {:ok, raw}

    # ACK replacement has no headroom shortcut: exercise the actual filesystem
    # failure in the synchronized staging write and require its ENOSPC reason.
    monitor = Process.monitor(spool)
    exit_reason = catch_exit(Spool.ack(spool, "audio", binding, receipt(spec, 1, 2)))
    assert contains_enospc?(exit_reason)
    assert_receive {:DOWN, ^monitor, :process, ^spool, reason}, 2_000
    assert contains_enospc?(reason)
    assert File.read!(ack_path) == ack_bytes
    assert File.read!(batch_path) == batch_bytes

    File.rm!(f.filler)
    {:ok, reopened} = Spool.start_link(root: f.root, limit: 4_194_304)
    Process.unlink(reopened)

    try do
      assert :ok = Spool.register(reopened, spec)
      assert Spool.watermark(reopened, "audio") == before
      assert Spool.get(reopened, "audio", {0, 0}) == {:ok, raw}
      assert File.read!(ack_path) == ack_bytes
      assert {:ok, _} = Spool.activate(reopened, "audio", spec, reply)
      assert :ok = Spool.ack(reopened, "audio", binding, receipt(spec, 1, 2))
      assert :absent = Spool.get(reopened, "audio", {0, 0})
      assert :ok = Spool.ack(reopened, "audio", binding, receipt(spec, 1, 2))
      assert Spool.watermark(reopened, "audio") == before
      assert Spool.stats(reopened).bytes == 0
    after
      if Process.alive?(reopened), do: GenServer.stop(reopened)
    end
  end

  defp receipt(spec, position, generation),
    do: %{
      "stream_id" => "audio",
      "source_epoch" => "0",
      "descriptor_ref" => spec.descriptor_ref,
      "fence" => "fence",
      "journal_id" => "journal",
      "journal_generation" => to_string(generation),
      "journal_digest" => MedEx.Serialization.sha256(to_string(generation)),
      "durable_sequence" => to_string(position),
      "durable_sample" => to_string(position)
    }

  defp frame(position) do
    {:ok, bytes} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: 0,
        config_epoch: 0,
        sequence: position,
        first_sample: position,
        sample_count: 1,
        payload: <<4, 0>>
      })

    bytes
  end

  defp contains_enospc?(:enospc), do: true

  defp contains_enospc?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.any?(&contains_enospc?/1)

  defp contains_enospc?(term) when is_list(term), do: Enum.any?(term, &contains_enospc?/1)

  defp contains_enospc?(term) when is_map(term),
    do: term |> Map.to_list() |> Enum.any?(&contains_enospc?/1)

  defp contains_enospc?(_), do: false

  defp exhaust(f) do
    {:ok, fd} = :file.open(f.filler, [:raw, :binary, :write, :exclusive])

    try do
      fill(fd, :binary.copy(<<0>>, 1_048_576), f.fill_limit)
    after
      :file.close(fd)
    end
  end

  defp fill(_, _, left) when left <= 0,
    do: flunk("fixture did not reach ENOSPC within declared bound")

  defp fill(fd, block, left) do
    case :file.write(fd, binary_part(block, 0, min(byte_size(block), left))) do
      :ok -> fill(fd, block, left - min(byte_size(block), left))
      {:error, :enospc} -> finish_fill(fd, :binary.copy(<<0>>, 4096), 256)
      other -> flunk("fixture fill did not produce ENOSPC: #{inspect(other)}")
    end
  end

  defp finish_fill(_, _, 0), do: flunk("fixture retained unexpected free blocks")

  defp finish_fill(fd, block, left) do
    case :file.write(fd, block) do
      :ok ->
        finish_fill(fd, block, left - 1)

      {:error, :enospc} ->
        assert :file.sync(fd) in [:ok, {:error, :enospc}]
        :ok

      other ->
        flunk("fixture final fill did not produce ENOSPC: #{inspect(other)}")
    end
  end
end
