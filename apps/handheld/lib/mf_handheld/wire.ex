defmodule MedFabric.Handheld.Wire do
  @moduledoc "Directional Fabric acquisition v3 client codec. No SDK workflow dialect."
  alias MedEx.{CanonicalJSON, ContractRules, Receipt, Serialization}
  @schema "medfabric.acquisition.v3"
  @base ~w(binding operation_id)
  @source %{
    "hello" =>
      {~w(operation_id api_revision acquisition encounter profile boot descriptors),
       ~w(operation_id api_revision acquisition encounter profile boot descriptors creation max_credit_frames max_credit_bytes)},
    "open_stream" =>
      {@base ++ ~w(stream descriptor_ref),
       @base ++
         ~w(acquisition generation lease stream descriptor_ref max_credit_frames max_credit_bytes)},
    "open_monitor" => {@base, @base ++ ~w(acquisition generation lease stream descriptor_ref)},
    "gap" =>
      {@base ++ ~w(id first end first_sequence next_sequence irreversible cause),
       @base ++ ~w(id first end first_sequence next_sequence irreversible cause stream)},
    "checkpoint" => {@base, @base},
    "finish_stream" => {@base ++ ~w(sequence sample), @base ++ ~w(sequence sample interruption)},
    "finish_acquisition" => {@base, @base ++ ~w(count digest)},
    "heartbeat" => {@base ++ ~w(nonce), @base ++ ~w(nonce boot)},
    "measurement" => {@base ++ ~w(event), @base ++ ~w(event fingerprint)},
    "probe" => {@base ++ ~w(stream), @base ++ ~w(stream)},
    "probe_reply" => {@base ++ ~w(id d2 d3), @base ++ ~w(id d2 d3)},
    "anchor" =>
      {@base ++ ~w(stream method sample_index tick error_us),
       @base ++ ~w(stream method sample_index tick error_us)},
    "status" => {@base, @base ++ ~w(state repeat_of event event_id reason)},
    "result" =>
      {@base ++
         ~w(id fingerprint boot target generation status epoch expected_epoch application gain),
       @base ++
         ~w(id fingerprint boot target generation status epoch expected_epoch application gain reason)}
  }
  @host %{
    "admitted" =>
      {~w(binding operation_id api_revision lease phase credit_frames credit_bytes authority_ms),
       @base ++
         ~w(api_revision lease credit_frames credit_bytes authority_ms phase stream_numbers descriptors handoff)},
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
    "result_saved" => {@base, @base ++ ~w(id fingerprint status)},
    "probe" => {@base ++ ~w(stream), @base ++ ~w(stream id sent_at)},
    "recorded" => {@base, @base ++ ~w(id fingerprint state)},
    "monitor_credit" => {@base, @base ++ ~w(credit_frames credit_bytes)},
    "refused" => {@base ++ ~w(reason), @base ++ ~w(reason retry fingerprint transport_sha256)},
    "error" => {~w(reason), @base ++ ~w(reason retry)}
  }

  def schema, do: @schema
  def specification, do: %{source: @source, host: @host}

  def encode(type, fields) when is_map(fields) do
    message = Map.merge(fields, %{"schema" => @schema, "type" => type})

    with false <- Map.has_key?(fields, "schema") or Map.has_key?(fields, "type"),
         :ok <- shape(message, @source),
         :ok <- source(message),
         raw = JSON.encode!(message, &encode_json/2),
         true <- byte_size(raw) <= 16_384 do
      {:ok, raw}
    else
      _ -> {:error, :profile_message_limit}
    end
  rescue
    _ -> {:error, :invalid_message}
  end

  def encode(_, _), do: {:error, :invalid_message}

  def decode(raw, allowed \\ Map.keys(@host))

  def decode(raw, allowed) when is_binary(raw) and byte_size(raw) <= 16_384 do
    with {:ok, %{"schema" => @schema, "type" => type} = message} <- JSON.decode(raw),
         true <- JSON.encode!(message, &encode_json/2) == raw,
         true <- type in allowed,
         :ok <- shape(message, @host),
         :ok <- reply(message) do
      {:ok, message}
    else
      _ -> {:error, :invalid_message}
    end
  rescue
    _ -> {:error, :invalid_message}
  end

  def decode(_, _), do: {:error, :message_limit}

  # Acquisition messages allow bounded JSON integers alongside MEJ1 values.
  defp encode_json(value, encoder) when is_map(value),
    do: :json.encode_key_value_list(Enum.sort(value), encoder)

  defp encode_json(value, encoder) when is_list(value), do: JSON.protocol_encode(value, encoder)
  defp encode_json(value, _) when is_integer(value), do: Integer.to_string(value)
  defp encode_json(value, _), do: CanonicalJSON.encode(value)

  defp shape(message, role) do
    with {required, allowed} <- role[message["type"]],
         true <- Enum.all?(required, &Map.has_key?(message, &1)),
         true <- Enum.all?(Map.keys(message), &(&1 in ["schema", "type" | allowed])),
         true <- Enum.all?(message, &field?/1) do
      :ok
    else
      _ -> {:error, :invalid_message}
    end
  end

  defp field?({"binding", value}) when is_map(value) do
    base = ~w(acquisition profile generation connection)
    fields = Enum.sort(Map.keys(value))

    fields in [
      Enum.sort(base),
      Enum.sort(base ++ ~w(stream)),
      Enum.sort(base ++ ~w(stream fence journal_id))
    ] and
      Enum.all?(value, &field?/1) and value["generation"] != "0"
  end

  defp field?({"binding", _}), do: false

  defp field?({key, value})
       when key in ~w(generation sequence sample first end first_sequence next_sequence count sample_index tick error_us d2 d3 epoch expected_epoch),
       do: match?({:ok, _}, Serialization.parse_uint64(value))

  defp field?({key, value})
       when key in ~w(acquisition encounter boot operation_id connection stream event_id id nonce repeat_of target fence journal_id),
       do:
         is_binary(value) and byte_size(value) in 1..96 and
           Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  defp field?({key, value}) when key in ~w(descriptor_ref fingerprint transport_sha256 digest),
    do: ContractRules.digest?(value)

  defp field?({"receipt", value}), do: match?({:ok, _}, Receipt.parse(value))
  defp field?({"api_revision", value}), do: value === 3
  defp field?({"profile", value}), do: value in ~w(paired_exam plx_spot_check browser_microphone)

  defp field?({key, value}) when key in ~w(max_credit_frames credit_frames),
    do: is_integer(value) and value in 0..32

  defp field?({key, value}) when key in ~w(max_credit_bytes credit_bytes),
    do: is_integer(value) and value in 0..262_144

  defp field?({key, value}) when key in ~w(authority_ms remaining_ms command_remaining_ms),
    do: is_integer(value) and value in 0..30_000

  defp field?({key, value}) when key in ~w(lease creation),
    do: is_binary(value) and byte_size(value) in 16..512

  defp field?({key, value}) when key in ~w(retry irreversible stop_requested),
    do: is_boolean(value)

  defp field?({"phase", value}),
    do:
      value in ~w(capturing settlement_pending finalizing sealed verification_blocked integrity_blocked)

  defp field?({key, value}) when key in ~w(terminal disposition),
    do: value in ~w(finished interrupted failed no_evidence)

  defp field?({"event", value}),
    do:
      match?({:ok, _}, Serialization.measurement(value)) or
        match?({:ok, _}, Serialization.status_event(value))

  defp field?({"descriptors", value}) when is_map(value),
    do:
      map_size(value) <= 3 and
        Enum.all?(value, fn {name, spec} ->
          name in ~w(audio ecg monitor) and match?({:ok, _}, Serialization.stream_spec(spec))
        end)

  defp field?({"descriptors", _}), do: false

  defp field?({"stream_numbers", value}) when is_map(value),
    do:
      map_size(value) in 1..3 and
        Enum.all?(value, fn {key, number} -> key in ~w(audio ecg monitor) and number in 1..3 end)

  defp field?({"stream_numbers", _}), do: false

  defp field?({key, value}) when key in ~w(command result application),
    do: is_map(value) and bounded?(value, 0)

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
  defp field?({_, value}), do: bounded?(value, 0)

  defp source(%{"type" => "hello", "api_revision" => 3} = value), do: positive_credit(value)

  defp source(%{"type" => "gap"} = value) do
    if value["irreversible"] == true and value["operation_id"] == "gap-" <> value["id"] and
         byte_size(value["id"]) <= 92 and
         String.to_integer(value["end"]) > String.to_integer(value["first"]) and
         String.to_integer(value["next_sequence"]) >= String.to_integer(value["first_sequence"]),
       do: :ok,
       else: {:error, :invalid_gap}
  end

  defp source(%{"type" => type} = value) when type in ~w(open_stream open_monitor),
    do:
      if(
        Enum.all?(
          ~w(acquisition generation),
          &(not Map.has_key?(value, &1) or value[&1] == value["binding"][&1])
        ),
        do: :ok,
        else: {:error, :binding_mismatch}
      )

  defp source(%{"type" => "finish_acquisition"} = value),
    do:
      if(Map.has_key?(value, "count") == Map.has_key?(value, "digest"),
        do: :ok,
        else: {:error, :invalid_inventory}
      )

  defp source(%{"type" => "result"} = value),
    do:
      if(
        value["status"] in ~w(applied rejected expired outcome_unknown) and
          value["gain"] in ~w(unity half),
        do: :ok,
        else: {:error, :invalid_result}
      )

  defp source(_), do: :ok

  defp positive_credit(value),
    do:
      if(
        Enum.all?(
          ~w(max_credit_frames max_credit_bytes),
          &(not Map.has_key?(value, &1) or value[&1] > 0)
        ),
        do: :ok,
        else: {:error, :credit_limit}
      )

  defp reply(%{"type" => "durable"} = value) do
    waveform =
      Map.has_key?(value, "receipt") and not Map.has_key?(value, "event_id") and
        (not Map.has_key?(value, "fingerprint") or
           String.starts_with?(value["operation_id"] || "", "gap-"))

    event =
      Map.has_key?(value, "event_id") and Map.has_key?(value, "fingerprint") and
        not Map.has_key?(value, "receipt")

    if waveform or event, do: :ok, else: {:error, :invalid_durable}
  end

  defp reply(%{"type" => "stream_closed"} = value),
    do:
      if(
        value["terminal"] in ~w(finished interrupted failed) and
          Enum.all?(
            ~w(credit_frames credit_bytes),
            &(not Map.has_key?(value, &1) or value[&1] == 0)
          ),
        do: :ok,
        else: {:error, :writable_terminal}
      )

  defp reply(_), do: :ok

  defp bounded?(_, depth) when depth > 16, do: false
  defp bounded?(v, _) when is_binary(v), do: byte_size(v) <= 8192 and String.valid?(v)
  defp bounded?(v, _) when is_integer(v), do: v in -2_147_483_648..2_147_483_647
  defp bounded?(v, _) when is_boolean(v) or is_nil(v), do: true

  defp bounded?(v, depth) when is_list(v),
    do: length(v) <= 256 and Enum.all?(v, &bounded?(&1, depth + 1))

  defp bounded?(v, depth) when is_map(v),
    do:
      map_size(v) <= 64 and
        Enum.all?(v, fn {k, x} ->
          is_binary(k) and byte_size(k) <= 96 and bounded?(x, depth + 1)
        end)

  defp bounded?(_, _), do: false
end
