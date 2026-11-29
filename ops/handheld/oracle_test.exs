Code.require_file("oracle.exs", __DIR__)
ExUnit.start()

defmodule MedFabric.Acceptance.OracleTest do
  use ExUnit.Case, async: true
  alias MedFabric.Acceptance.Oracle

  test "independent known-answer sample hashes cover s16, gap, s24 and gain" do
    assert Oracle.sha(Oracle.samples(0, 8, 1, 2, 37, 1, [], 1)) ==
             "05ca032bf26c0d2090512e815855f44cf4cd852eff7da0dc659e39f077631200"

    assert Oracle.sha(Oracle.samples(0, 8, 2, 3, 37, 2, [{2, 4}], 1)) ==
             "cd95a0fe5df589de96aa5f1ac2f8b874ed4e9019705dd234868f3c07c44b6ade"

    assert Oracle.sha(Oracle.samples(0, 8, 1, 2, 37, 1, [], 2)) ==
             "6aa9b5e55d36b819ba9cda32306d4ea1fd4a3996a174d73967e44f53c596ae89"
  end

  setup do
    root = Path.join(System.tmp_dir!(), "mf-oracle-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    File.write!(
      Path.join(root, "descriptor.json"),
      JSON.encode!(%{
        "stream_id" => "audio",
        "source_epoch" => "0",
        "encoding" => "s16le",
        "channels" => [%{"id" => "audio"}],
        "capabilities" => %{"max_frame_samples" => "960", "max_payload_bytes" => "1920"}
      })
    )

    {:ok, root: root}
  end

  test "MBQ1 cutoff verifies the whole batch, a partial receipt and independently lagging P", %{
    root: root
  } do
    File.write!(
      Path.join(root, "source.json"),
      JSON.encode!(%{"done" => false, "sequence" => 0, "sample" => 0})
    )

    path = Path.join(root, "7-100.batch")
    write_ack(root, 7, 100)
    File.write!(path, batch([frame(7, 100), frame(8, 120), frame(9, 140)]))
    assert Oracle.restart_cutoff!(root) == 160
    write_ack(root, 8, 120)
    assert Oracle.restart_cutoff!(root) == 160
    write_ack(root, 10, 160)
    File.rm!(path)
    assert Oracle.restart_cutoff!(root) == 160
    write_ack(root, 7, 100)
    File.write!(path, <<0::256>> <> frame(7, 100))

    assert_raise RuntimeError, ~r/Corrupt independent spool/, fn ->
      Oracle.restart_cutoff!(root)
    end
  end

  test "P ahead of L never invents local bytes, and mid-record D is refused", %{root: root} do
    File.write!(
      Path.join(root, "source.json"),
      JSON.encode!(%{"done" => false, "sequence" => 99, "sample" => 9999})
    )

    File.write!(Path.join(root, "0-0.batch"), batch([frame(0, 0)]))
    assert Oracle.restart_cutoff!(root) == 20
    write_ack(root, 1, 10)
    assert_raise RuntimeError, ~r/mid-record/, fn -> Oracle.restart_cutoff!(root) end
  end

  test "gap-only batches advance exact coverage and reject noncanonical or mixed contents", %{
    root: root
  } do
    write_ack(root, 7, 100)

    gap = %{
      "id" => "lost-source",
      "first" => "100",
      "end" => "160",
      "first_sequence" => "7",
      "next_sequence" => "10",
      "irreversible" => true,
      "cause" => "source_overflow"
    }

    path = Path.join(root, "7-100.batch")
    File.write!(path, batch([canonical(gap)]))
    assert Oracle.restart_cutoff!(root) == 160

    for changed <- [
          Map.put(gap, "first", "0100"),
          Map.put(gap, "type", "gap"),
          Map.put(gap, "irreversible", false)
        ] do
      File.write!(path, batch([canonical(changed)]))

      assert_raise RuntimeError, ~r/Invalid independent source gap/, fn ->
        Oracle.restart_cutoff!(root)
      end
    end

    File.write!(path, batch([canonical(gap), frame(10, 160)]))
    assert_raise RuntimeError, ~r/batch continuity/, fn -> Oracle.restart_cutoff!(root) end
  end

  test "batch digest cannot make truncated lengths, duplicate ranges or trailing bytes valid", %{
    root: root
  } do
    body = <<"MBQ1", 1::32, 1000::32, 0>>
    File.write!(Path.join(root, "0-0.batch"), body <> :crypto.hash(:sha256, body))
    assert_raise RuntimeError, ~r/batch framing/, fn -> Oracle.restart_cutoff!(root) end
    File.write!(Path.join(root, "0-0.batch"), batch([frame(0, 0)]))
    File.write!(Path.join(root, "1-20.batch"), batch([frame(2, 40)]))
    assert_raise RuntimeError, ~r/filename mismatch/, fn -> Oracle.restart_cutoff!(root) end
  end

  defp frame(q, sample),
    do:
      <<"MEX1", 1, 0, 48::16, 1::32, 0::32, 0::32, q::64, sample::64, 20::32, 40::32, 0::32,
        0::320>>

  defp batch(records) do
    body =
      IO.iodata_to_binary([
        "MBQ1",
        <<length(records)::32>>,
        Enum.map(records, fn raw -> [<<byte_size(raw)::32>>, raw] end)
      ])

    body <> :crypto.hash(:sha256, body)
  end

  defp canonical(map),
    do:
      "{" <>
        Enum.map_join(Enum.sort(map), ",", fn {key, value} ->
          JSON.encode!(key) <> ":" <> JSON.encode!(value)
        end) <> "}"

  defp write_ack(root, q, sample),
    do:
      File.write!(
        Path.join(root, "ack.json"),
        JSON.encode!(%{
          "receipt" => %{
            "durable_sequence" => to_string(q),
            "durable_sample" => to_string(sample)
          }
        })
      )
end
