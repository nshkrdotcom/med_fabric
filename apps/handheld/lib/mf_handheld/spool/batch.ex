defmodule MedFabric.Handheld.Spool.Batch do
  @moduledoc false
  @max_records 64
  @max_body 262_144
  @max_record 65_584
  @max_file @max_body + 8 + @max_records * 4 + 32

  def encode(records) when is_list(records) and length(records) in 1..@max_records do
    if Enum.all?(records, &(is_binary(&1) and byte_size(&1) in 1..@max_record)) and
         Enum.reduce(records, 0, &(byte_size(&1) + &2)) <= @max_body do
      body =
        IO.iodata_to_binary([
          "MBQ1",
          <<length(records)::unsigned-big-32>>,
          Enum.map(records, fn raw -> [<<byte_size(raw)::unsigned-big-32>>, raw] end)
        ])

      {:ok, body <> :crypto.hash(:sha256, body)}
    else
      {:error, :batch_limit}
    end
  end

  def encode(_), do: {:error, :batch_limit}

  def decode(bytes) when is_binary(bytes) and byte_size(bytes) in 45..@max_file do
    body_size = byte_size(bytes) - 32
    <<body::binary-size(^body_size), digest::binary-size(32)>> = bytes

    with true <- :crypto.hash(:sha256, body) == digest,
         <<"MBQ1", count::unsigned-big-32, records::binary>> <- body,
         true <- count in 1..@max_records,
         {:ok, entries} <- records(records, count, 8, 0, []) do
      {:ok, entries, digest}
    else
      _ -> {:error, :corrupt_batch}
    end
  end

  def decode(_), do: {:error, :batch_limit}

  defp records(<<>>, 0, _, total, entries) when total <= @max_body,
    do: {:ok, Enum.reverse(entries)}

  defp records(<<size::unsigned-big-32, rest::binary>>, count, offset, total, entries)
       when count > 0 and size in 1..@max_record and byte_size(rest) >= size and
              total + size <= @max_body do
    <<raw::binary-size(^size), tail::binary>> = rest

    records(tail, count - 1, offset + 4 + size, total + size, [
      %{raw: raw, offset: offset + 4, length: size} | entries
    ])
  end

  defp records(_, _, _, _, _), do: {:error, :corrupt_batch}
end
