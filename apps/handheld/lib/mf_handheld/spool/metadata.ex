defmodule MedFabric.Handheld.Spool.Metadata do
  @moduledoc false
  @max_records 100_000
  @max_commands 4096
  @escaped_id_bytes 6 * 256
  @ordinary_bytes 4_194_304
  # ContractRules.id?/1 accepts 256 UTF-8 bytes, including JSON control escapes.
  # An inventory entry has two strings, a comma, brackets and an outer comma.
  @inventory_bytes @max_records * (@escaped_id_bytes + 64 + 8) + 1
  # Each cache entry repeats its ID three times and boot twice. The remaining
  # 1,193 bytes cover keys/punctuation, two fingerprints, maximum counters,
  # fixed command/result values and a fully escaped 96-byte reason.
  # The outer ledger adds one boot and 57 bytes including the final delimiter.
  @monitor_bytes @escaped_id_bytes + 57 + @max_commands * (5 * @escaped_id_bytes + 1193)

  def max_records, do: @max_records
  def max_commands, do: @max_commands

  def limit(path) do
    case {Path.basename(Path.dirname(path)), Path.basename(path)} do
      {_, "inventory.json"} -> @inventory_bytes
      {"events", "seal.json"} -> @inventory_bytes
      {_, "monitor.json"} -> @monitor_bytes
      _ -> @ordinary_bytes
    end
  end

  def decode!(bytes, limit) when is_binary(bytes) do
    if byte_size(bytes) > limit, do: raise(ArgumentError, "metadata limit")

    decoders = [
      object_start: fn _ -> %{} end,
      object_push: &push!/3,
      object_finish: fn object, parent -> {object, parent} end
    ]

    case JSON.decode(bytes, nil, decoders) do
      {value, nil, rest} ->
        if String.trim(rest) == "", do: value, else: raise(ArgumentError, "invalid metadata")

      _ ->
        raise ArgumentError, "invalid metadata"
    end
  end

  defp push!(key, value, object) do
    if Map.has_key?(object, key), do: raise(ArgumentError, "duplicate metadata key")
    Map.put(object, key, value)
  end
end
