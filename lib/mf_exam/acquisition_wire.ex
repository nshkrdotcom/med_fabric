defmodule MedFabric.Exam.AcquisitionWire do
  @moduledoc "Fabric acquisition v3 host role. Decode source requests; encode only host replies."
  alias MedEx.{CanonicalJSON, ContractRules, Receipt, Serialization}
  @schema "medfabric.acquisition.v3"
  @max_json 16_384
  @base ~w(binding operation_id)
  # Required keys and the complete per-operation key inventory. No extension keys.
  @messages %{
    "hello" =>
      {~w(operation_id api_revision acquisition encounter profile boot descriptors),
       ~w(operation_id api_revision acquisition encounter profile boot descriptors creation max_credit_frames max_credit_bytes)},
    "admitted" =>
      {~w(binding operation_id api_revision lease credit_frames credit_bytes authority_ms phase),
       ~w(binding operation_id api_revision lease credit_frames credit_bytes authority_ms phase stream_numbers descriptors handoff)},
    "open_stream" =>
      {~w(binding operation_id stream descriptor_ref),
       @base ++
         ~w(acquisition generation lease stream descriptor_ref max_credit_frames max_credit_bytes)},
    "gap" =>
      {@base ++ ~w(id first end first_sequence next_sequence irreversible cause),
       @base ++ ~w(id first end first_sequence next_sequence irreversible cause stream)},
    "checkpoint" => {@base, @base},
    "finish_stream" => {@base ++ ~w(sequence sample), @base ++ ~w(sequence sample interruption)},
    "finish_acquisition" => {@base, @base ++ ~w(count digest)},
    "heartbeat" => {@base ++ ~w(nonce), @base ++ ~w(nonce boot)},
    "heartbeat_reply" =>
      {@base ++ ~w(nonce boot generation remaining_ms),
       @base ++
         ~w(nonce boot generation remaining_ms command_remaining_ms command stop_requested phase)},
    "command" =>
      {@base ++ ~w(nonce boot generation remaining_ms command_remaining_ms command),
       @base ++ ~w(nonce boot generation remaining_ms command_remaining_ms command stop_requested)},
    "state_query" =>
      {@base ++ ~w(nonce boot generation remaining_ms command),
       @base ++
         ~w(nonce boot generation remaining_ms command_remaining_ms command stop_requested id fingerprint)},
    "measurement" => {@base ++ ~w(event), @base ++ ~w(event fingerprint)},
    "result" =>
      {@base ++
         ~w(id fingerprint boot target generation status epoch expected_epoch application gain),
       @base ++
         ~w(id fingerprint boot target generation status epoch expected_epoch application gain reason)},
    "result_saved" => {@base, @base ++ ~w(id fingerprint status)},
    "probe" => {@base ++ ~w(stream), @base ++ ~w(stream id sent_at)},
    "probe_reply" => {@base ++ ~w(id d2 d3), @base ++ ~w(id d2 d3)},
    "anchor" =>
      {@base ++ ~w(stream method sample_index tick error_us),
       @base ++ ~w(stream method sample_index tick error_us)},
    "status" => {@base, @base ++ ~w(state repeat_of event event_id reason)},
    "recorded" => {@base, @base ++ ~w(id fingerprint state)},
    "open_monitor" => {@base, @base ++ ~w(acquisition generation lease stream descriptor_ref)},
    "monitor_credit" => {@base, @base ++ ~w(credit_frames credit_bytes)},
    "durable" =>
      {~w(binding), @base ++ ~w(receipt event_id fingerprint handoff credit_frames credit_bytes)},
    "stream_closed" =>
      {@base ++ ~w(receipt terminal),
       @base ++ ~w(receipt terminal reason handoff credit_frames credit_bytes)},
    "sealed" => {@base ++ ~w(digest disposition), @base ++ ~w(digest disposition)},
    "settlement_pending" => {@base, @base},
    "finalizing" => {@base, @base},
    "verification_blocked" => {@base ++ ~w(reason), @base ++ ~w(reason)},
    "integrity_blocked" => {@base ++ ~w(reason), @base ++ ~w(reason)},
    "inventory_pending" => {@base, @base ++ ~w(count digest)},
    "refused" => {@base ++ ~w(reason), @base ++ ~w(reason retry fingerprint transport_sha256)},
    "error" => {~w(reason), @base ++ ~w(reason retry)}
  }
  @counters ~w(generation sequence sample first end first_sequence next_sequence count sample_index tick error_us d2 d3 epoch expected_epoch applied_sample observed_at)
  @identifiers ~w(acquisition encounter boot operation_id connection stream event_id id nonce repeat_of target)

  @requests ~w(hello open_stream open_monitor gap checkpoint finish_stream finish_acquisition heartbeat measurement result probe probe_reply anchor status)
  @replies ~w(admitted durable stream_closed sealed settlement_pending finalizing verification_blocked integrity_blocked inventory_pending heartbeat_reply command state_query result_saved probe recorded monitor_credit refused error)

  @source Map.take(@messages, @requests)
          |> Map.put("probe", {@base ++ ~w(stream), @base ++ ~w(stream)})
  @host Map.take(@messages, @replies)
  def schema, do: @schema
  def specification, do: %{source: @source, host: @host}

  def decode(bytes), do: decode(bytes, @requests)

  def decode(bytes, allowed)
      when is_binary(bytes) and byte_size(bytes) <= @max_json and is_list(allowed) do
    decoders = [
      object_start: fn _ -> %{} end,
      object_push: fn key, value, object ->
        if Map.has_key?(object, key), do: throw(:duplicate_protocol_key)
        Map.put(object, key, value)
      end,
      object_finish: fn object, parent -> {object, parent} end
    ]

    case JSON.decode(bytes, nil, decoders) do
      {%{"schema" => @schema, "type" => type} = message, nil, remaining} ->
        decode_message(type, message, remaining, allowed)

      _ ->
        {:error, :invalid_message}
    end
  rescue
    _ -> {:error, :invalid_message}
  catch
    :duplicate_protocol_key -> {:error, :duplicate_key}
  end

  def decode(_, _), do: {:error, :message_limit}

  defp decode_message(type, message, remaining, allowed) do
    cond do
      not is_binary(type) or type not in @requests or type not in allowed ->
        {:error, :unsupported_message}

      String.trim(remaining) != "" ->
        {:error, :invalid_message}

      true ->
        validate(message, @source)
    end
  end

  def encode(type, fields) when is_binary(type) and is_map(fields) do
    if type not in @replies or Map.has_key?(fields, "schema") or Map.has_key?(fields, "type") do
      {:error, :reserved_field}
    else
      message = Map.merge(fields, %{"schema" => @schema, "type" => type})

      with {:ok, ^message} <- validate(message, @host), do: encode_message(message)
    end
  rescue
    _ -> {:error, :invalid_message}
  end

  def encode(_, _), do: {:error, :invalid_message}

  defp encode_message(message) do
    bytes = JSON.encode!(message, &encode_json/2)
    if byte_size(bytes) <= @max_json, do: {:ok, bytes}, else: {:error, :message_limit}
  end

  # Acquisition messages allow bounded JSON integers alongside MEJ1 values.
  defp encode_json(value, encoder) when is_map(value),
    do: :json.encode_key_value_list(Enum.sort(value), encoder)

  defp encode_json(value, encoder) when is_list(value), do: JSON.protocol_encode(value, encoder)
  defp encode_json(value, _) when is_integer(value), do: Integer.to_string(value)
  defp encode_json(value, _), do: CanonicalJSON.encode(value)

  defp validate(%{"type" => type} = message, inventory) do
    case Map.fetch(inventory, type) do
      {:ok, {required, allowed}} ->
        valid =
          Enum.all?(required, &Map.has_key?(message, &1)) and
            Enum.all?(Map.keys(message), &(&1 in ["schema", "type" | allowed])) and
            Enum.all?(message, &field?/1) and special?(type, message)

        if valid, do: {:ok, message}, else: {:error, :invalid_message}

      :error ->
        {:error, :unsupported_message}
    end
  end

  defp field?({key, value}) when key in @counters,
    do: match?({:ok, _}, Serialization.parse_uint64(value))

  defp field?({key, value}) when key in @identifiers, do: identifier?(value)
  defp field?({"binding", value}), do: binding?(value)
  defp field?({"receipt", value}), do: match?({:ok, _}, Receipt.parse(value))
  defp field?({"api_revision", value}), do: value == 3

  defp field?({key, value}) when key in ~w(max_credit_frames credit_frames),
    do: is_integer(value) and value in 0..32

  defp field?({key, value}) when key in ~w(max_credit_bytes credit_bytes),
    do: is_integer(value) and value in 0..262_144

  defp field?({key, value}) when key in ~w(authority_ms remaining_ms command_remaining_ms),
    do: is_integer(value) and value in 0..30_000

  defp field?({key, value})
       when key in ~w(descriptor_ref fingerprint transport_sha256 digest),
       do: ContractRules.digest?(value)

  defp field?({"profile", value}), do: value in ~w(paired_exam plx_spot_check browser_microphone)

  defp field?({key, value}) when key in ~w(lease creation),
    do: is_binary(value) and byte_size(value) in 16..512

  defp field?({key, value}) when key in ~w(irreversible stop_requested), do: is_boolean(value)

  defp field?({key, value}) when key in ~w(terminal disposition),
    do: value in ~w(finished interrupted failed no_evidence)

  defp field?({"retry", value}), do: is_boolean(value)

  defp field?({"phase", value}),
    do:
      value in ~w(capturing settlement_pending finalizing sealed integrity_blocked verification_blocked)

  defp field?({"event", value}),
    do:
      match?({:ok, _}, Serialization.measurement(value)) or
        match?({:ok, _}, Serialization.status_event(value))

  defp field?({"descriptors", value}),
    do:
      is_map(value) and map_size(value) <= 3 and
        Enum.all?(value, fn {key, descriptor} ->
          key in ~w(audio ecg monitor) and match?({:ok, _}, Serialization.stream_spec(descriptor))
        end)

  defp field?({"stream_numbers", value}),
    do:
      is_map(value) and map_size(value) in 1..3 and
        Enum.all?(value, fn {k, v} -> k in ~w(audio ecg monitor) and v in 1..3 end)

  defp field?({"handoff", value}) when is_map(value) do
    ancestors = Map.get(value, "ancestors", [])

    Map.keys(value) -- ~w(asserted_by imported previous successor ancestors) == [] and
      value["asserted_by"] == "authenticated_host" and is_list(ancestors) and
      length(ancestors) < MedEx.RecordingLimits.maximum().predecessor_depth and
      Enum.all?(
        [value["previous"], value["successor"], value["imported"] | ancestors],
        &match?({:ok, _}, Receipt.parse(&1))
      )
  end

  defp field?({"handoff", _}), do: false

  defp field?({key, value}) when key in ~w(command result application),
    do: is_map(value) and bounded?(value, 0)

  defp field?({key, value}) when key in ~w(schema type), do: is_binary(value)
  defp field?({_, value}), do: bounded?(value, 0)

  defp special?("durable", m), do: durable_waveform?(m) or durable_event?(m)

  defp special?("stream_closed", m),
    do:
      match?({:ok, _}, Receipt.parse(m["receipt"])) and
        m["terminal"] in ~w(finished interrupted failed) and
        (not Map.has_key?(m, "credit_frames") or m["credit_frames"] == 0) and
        (not Map.has_key?(m, "credit_bytes") or m["credit_bytes"] == 0)

  defp special?("hello", m),
    do: Enum.all?(~w(max_credit_frames max_credit_bytes), &(not Map.has_key?(m, &1) or m[&1] > 0))

  defp special?("finish_acquisition", m),
    do: Map.has_key?(m, "count") == Map.has_key?(m, "digest")

  defp special?("gap", m),
    do:
      m["irreversible"] == true and byte_size(m["id"]) <= 92 and
        m["operation_id"] == "gap-" <> m["id"] and
        String.to_integer(m["end"]) > String.to_integer(m["first"]) and
        String.to_integer(m["next_sequence"]) >= String.to_integer(m["first_sequence"])

  defp special?("result", m),
    do:
      m["status"] in ~w(applied rejected expired outcome_unknown) and m["gain"] in ~w(unity half)

  defp special?(type, m) when type in ~w(open_stream open_monitor) do
    Enum.all?(~w(acquisition generation), fn key ->
      not Map.has_key?(m, key) or m[key] == m["binding"][key]
    end)
  end

  defp special?(_, _), do: true

  defp durable_waveform?(m) do
    Map.has_key?(m, "receipt") and not Map.has_key?(m, "event_id") and
      (not Map.has_key?(m, "fingerprint") or
         (String.starts_with?(m["operation_id"] || "", "gap-") and
            ContractRules.digest?(m["fingerprint"]))) and
      match?({:ok, _}, Receipt.parse(m["receipt"]))
  end

  defp durable_event?(m) do
    identifier?(m["event_id"]) and ContractRules.digest?(m["fingerprint"]) and
      not Map.has_key?(m, "receipt")
  end

  defp binding?(b) when is_map(b) do
    required = ~w(acquisition profile generation connection)

    Enum.sort(Map.keys(b)) in Enum.map(
      [required, required ++ ~w(stream), required ++ ~w(stream fence journal_id)],
      &Enum.sort/1
    ) and
      Enum.all?(b, fn
        {"profile", p} -> p in ~w(paired_exam plx_spot_check browser_microphone)
        {"generation", g} -> match?({:ok, n} when n > 0, Serialization.parse_uint64(g))
        {_, v} -> identifier?(v)
      end)
  end

  defp binding?(_), do: false

  defp identifier?(v),
    do: is_binary(v) and byte_size(v) in 1..96 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, v)

  defp bounded?(_, depth) when depth > 8, do: false
  defp bounded?(v, _) when is_binary(v), do: byte_size(v) <= 8192 and String.valid?(v)
  defp bounded?(v, _) when is_boolean(v) or is_nil(v), do: true
  defp bounded?(v, _) when is_integer(v), do: v >= -2_147_483_648 and v <= 2_147_483_647

  defp bounded?(v, depth) when is_list(v),
    do: length(v) <= 256 and Enum.all?(v, &bounded?(&1, depth + 1))

  defp bounded?(v, depth) when is_map(v),
    do:
      map_size(v) <= 64 and
        Enum.all?(v, fn {k, val} ->
          is_binary(k) and byte_size(k) <= 96 and bounded?(val, depth + 1)
        end)

  defp bounded?(_, _), do: false
end
