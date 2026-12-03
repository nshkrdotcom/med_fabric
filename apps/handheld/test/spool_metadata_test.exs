defmodule MedFabric.Handheld.SpoolMetadataTest do
  use ExUnit.Case, async: true
  alias MedFabric.Handheld.{DeviceControl, Session, Spool}
  alias MedFabric.Handheld.Spool.Metadata

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-metadata-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "legal inventories above the former 4 MiB limit survive restart", %{root: root} do
    inventory = inventory(30_000, 96, "i")
    bytes = JSON.encode!(inventory)
    assert byte_size(bytes) > 4_194_304
    owner = start_supervised!({Spool, root: root, queue: "root"})
    assert :ok = Spool.write_metadata(owner, "inventory.json", bytes)
    stop_supervised!(Spool)
    start_supervised!({Spool, root: root, queue: "root"})
    assert {:ok, ^inventory} = Session.final_inventory(root)

    # A fully reclaimed event queue still retains its identical sealed inventory.
    stop_supervised!(Spool)
    File.mkdir!(Path.join(root, "events"))
    File.write!(Path.join([root, "events", "seal.json"]), bytes, [:sync])
    File.rm!(Path.join(root, "inventory.json"))
    assert {:ok, ^inventory} = Session.final_inventory(root)
  end

  test "a full accepted command ledger above 4 MiB survives restart", %{root: root} do
    ledger = ledger(4096, 96, "b")
    bytes = JSON.encode!(ledger)
    assert byte_size(bytes) > 4_194_304
    owner = start_supervised!({Spool, root: root, queue: "root"})
    assert :ok = Spool.write_metadata(owner, "monitor.json", bytes)
    stop_supervised!(Spool)
    start_supervised!({Spool, root: root, queue: "root"})

    assert {:ok, ^ledger} =
             DeviceControl.load_ledger(Path.join(root, "monitor.json"), ledger["boot"])
  end

  test "file caps cover maximum accepted JSON shapes including escaped identifiers" do
    id = :binary.copy(<<0>>, 256)
    row = JSON.encode!([id, String.duplicate("f", 64)])
    assert Metadata.max_records() == 100_000
    assert Metadata.max_commands() == 4096
    assert byte_size(row) == 1607
    assert Metadata.limit("inventory.json") == 2 + 100_000 * byte_size(row) + 99_999
    assert Metadata.limit("events/seal.json") == 160_800_001

    ledger = ledger(1, 256, <<0>>)
    entry = ledger["cache"] |> Map.values() |> hd()
    entry = %{entry | "command" => Map.put(entry["command"], "id", id)}
    entry = %{entry | "result" => Map.put(entry["result"], "id", id)}
    member_bytes = byte_size(JSON.encode!(%{id => entry})) - 2
    empty_bytes = byte_size(JSON.encode!(%{ledger | "cache" => %{}}))
    assert member_bytes == 8872
    assert empty_bytes == 1594
    assert Metadata.limit("monitor.json") == empty_bytes + 4096 * member_bytes + 4095
    assert Metadata.limit("identity.json") == 4_194_304
    assert Metadata.limit("audio/seal.json") == 4_194_304
  end

  test "oversized sparse metadata is refused before reading its contents", %{root: root} do
    File.mkdir!(Path.join(root, "events"))

    for name <- ["identity.json", "inventory.json", "events/seal.json", "monitor.json"] do
      path = Path.join(root, name)
      {:ok, fd} = :file.open(String.to_charlist(path), [:write, :raw, :binary])

      try do
        limit = Metadata.limit(path)
        {:ok, ^limit} = :file.position(fd, limit)
        :ok = :file.write(fd, <<0>>)
      after
        :file.close(fd)
      end

      assert_raise ArgumentError, "unsafe metadata path or size", fn ->
        Spool.read_json(path, nil)
      end
    end
  end

  test "metadata refusal retains the installed witness and bounds trace appends", %{root: root} do
    owner = start_supervised!({Spool, root: root, queue: "root"})
    assert :ok = Spool.write_metadata(owner, "result.json", "{}")

    assert {:error, :metadata_limit} =
             Spool.write_metadata(owner, "result.json", :binary.copy(<<0>>, 4_194_305))

    assert File.read!(Path.join(root, "result.json")) == "{}"
    assert {:error, :invalid_spool_operation} = Spool.write_metadata(owner, "../escape", "{}")
    assert :ok = Spool.append_trace(owner, :binary.copy(<<0>>, 512))

    assert {:error, :invalid_spool_operation} =
             Spool.append_trace(owner, :binary.copy(<<0>>, 513))

    assert File.stat!(Path.join(root, "monitor-truth.jsonl")).size == 512
  end

  @tag :metadata_stress
  @tag timeout: 120_000
  test "maximum inventory count and escaped ID width roundtrip in the resource lane", %{
    root: root
  } do
    inventory = inventory(100_000, 256, <<0>>)
    bytes = JSON.encode!(inventory)
    assert byte_size(bytes) > 150_000_000
    assert byte_size(bytes) <= Metadata.limit("inventory.json")
    owner = start_supervised!({Spool, root: root, queue: "root"})
    assert :ok = Spool.write_metadata(owner, "inventory.json", bytes)
    stop_supervised!(Spool)
    assert {:ok, ^inventory} = Session.final_inventory(root)
  end

  defp inventory(count, width, padding) do
    for number <- 1..count,
        do: [identifier(number, width, padding), String.duplicate("f", 64)]
  end

  defp ledger(count, width, padding) do
    boot = :binary.copy(padding, width)

    cache =
      Map.new(1..count, fn number ->
        id = identifier(number, width, padding)

        command = %{
          "id" => id,
          "fingerprint" => String.duplicate("f", 64),
          "boot" => boot,
          "target" => "handheld_monitor",
          "generation" => "9223372036854775807",
          "expected_epoch" => "4294967293",
          "gain" => "unity",
          "op" => "set_monitor_gain"
        }

        result =
          command
          |> Map.delete("op")
          |> Map.merge(%{
            "status" => "outcome_unknown",
            "epoch" => "4294967294",
            "application" => %{
              "observed_at" => "18446744073709551615",
              "first_sample" => "18446744073709551615"
            },
            "reason" => :binary.copy(<<0>>, 96)
          })

        {id, %{"command" => command, "result" => result}}
      end)

    %{"boot" => boot, "epoch" => "4294967294", "gain" => "unity", "cache" => cache}
  end

  defp identifier(number, width, padding),
    do: number |> Integer.to_string() |> String.pad_leading(width, padding)
end
