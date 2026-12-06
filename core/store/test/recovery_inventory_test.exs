defmodule MedFabric.Store.RecoveryInventoryTest do
  use ExUnit.Case, async: true
  import Bitwise
  alias MedFabric.Store.Recovery.Inventory

  test "framed inventory exact compare rejects mutation, truncation, trailing data and changed rows" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "inventory-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    target = Path.join(dir, "inventory")

    rows = [
      %{"kind" => "header"},
      %{"kind" => "table", "table" => "encounters"},
      %{"kind" => "row", "row_sha256" => String.duplicate("0", 64)},
      %{"kind" => "table_end", "count" => "1"}
    ]

    producer = &emit_rows(rows, &1)
    assert {:ok, digest} = Inventory.publish(target <> ".part", target, producer)
    assert {:ok, ^digest} = Inventory.compare(target, producer)

    assert {:error, :inventory_publication_unknown} =
             Inventory.publish(target <> ".another", target, producer)

    assert {:ok, ^digest} = Inventory.compare(target, producer)
    bytes = File.read!(target)

    for offset <- [0, 6, div(byte_size(bytes), 2), byte_size(bytes) - 1] do
      <<head::binary-size(^offset), byte, tail::binary>> = bytes
      File.write!(target, head <> <<bxor(byte, 1)>> <> tail)
      assert {:error, _} = Inventory.compare(target, producer)
    end

    for changed <- [binary_part(bytes, 0, byte_size(bytes) - 1), bytes <> "extra"] do
      File.write!(target, changed)
      assert {:error, _} = Inventory.compare(target, producer)
    end

    File.write!(target, bytes)
    assert {:error, _} = Inventory.compare(target, fn emit -> emit.(%{"kind" => "different"}) end)
  end

  defp emit_rows(rows, emit) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case emit.(row) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
