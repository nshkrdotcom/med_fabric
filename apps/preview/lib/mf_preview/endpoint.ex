defmodule MedFabric.Preview.Endpoint do
  @moduledoc "Bounded private HTTP edge. Capability verification precedes peer allocation."
  import Plug.Conn
  alias MedEx.{ContractRules, Serialization}
  alias MedEx.Wire.FrameV1
  alias MedFabric.Preview.{Capability, Feed, Peer}
  def init(config), do: config

  def call(conn, config) do
    feed? = conn.method == "POST" and conn.path_info == ["feed"]
    token = make_ref()
    # Admit before body accumulation; feed and signaling never borrow each other's slots.
    admitted = if feed?, do: Feed.enter_feed(token), else: Feed.enter_signal(token)

    if admitted do
      try do
        with ["Bearer " <> secret] <- get_req_header(conn, "authorization"),
             true <-
               byte_size(secret) <= 4096 and Plug.Crypto.secure_compare(secret, config[:secret]),
             [id] <- get_req_header(conn, "x-acquisition"),
             true <- ContractRules.id?(id),
             limit = if(feed?, do: 1968, else: 40_960),
             {:ok, bytes, conn} <-
               read_body(conn, length: limit, read_length: limit, read_timeout: 1_000),
             true <- byte_size(bytes) <= limit,
             {:ok, result} <- dispatch(conn, id, bytes, config) do
          conn
          |> put_resp_header("cache-control", "no-store")
          |> put_resp_content_type("application/json")
          |> send_resp(200, JSON.encode!(result))
        else
          _ -> conn |> put_resp_header("cache-control", "no-store") |> send_resp(403, "Denied")
        end
      after
        if feed?, do: Feed.leave_feed(token), else: Feed.leave_signal(token)
      end
    else
      if conn.path_info in [["offer"], ["status"]] and
           Application.get_env(:mf_preview, :lab_diagnostics, false),
         do: IO.puts("preview-diagnostic signaling edge_busy")

      conn |> put_resp_header("cache-control", "no-store") |> send_resp(503, "Busy")
    end
  end

  defp dispatch(%{method: "POST", path_info: ["feed"]} = conn, id, bytes, _config) do
    with [kind] <- get_req_header(conn, "x-source-kind"),
         [profile] <- get_req_header(conn, "x-profile"),
         true <- {kind, profile} in [{"device", "paired_exam"}, {"browser", "browser_microphone"}],
         [generation] <- get_req_header(conn, "x-generation"),
         {:ok, gen} <- Serialization.parse_uint64(generation),
         true <- gen in 1..0x7FFFFFFFFFFFFFFF,
         [epoch] <- get_req_header(conn, "x-source-epoch"),
         {:ok, ep} <- Serialization.parse_uint64(epoch),
         [descriptor] <- get_req_header(conn, "x-descriptor-ref"),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, descriptor),
         {:ok,
          %FrameV1{stream_number: 3, source_epoch: ^ep, sample_count: 960, payload: pcm} = frame} <-
           FrameV1.decode(bytes),
         true <- byte_size(pcm) == 1920 do
      source = %{
        "acquisition" => id,
        "source_kind" => kind,
        "profile" => profile,
        "generation" => generation,
        "source_epoch" => epoch,
        "descriptor_ref" => descriptor
      }

      Feed.offer(source, frame)

      {:ok, %{"credit" => 1}}
    else
      _ -> {:error, :invalid_monitor_frame}
    end
  end

  defp dispatch(%{method: "POST", path_info: [op]}, id, bytes, config)
       when op in ~w(offer status close renew) do
    with true <- byte_size(bytes) <= 40_960,
         {:ok, body} when is_map(body) <- decode_object(bytes),
         true <-
           Enum.sort(Map.keys(body)) == if(op == "offer", do: ["sdp", "token"], else: ["token"]),
         true <- op != "offer" or (is_binary(body["sdp"]) and byte_size(body["sdp"]) in 1..32_768),
         {:ok, grant} <-
           Capability.verify(body["token"], id, config[:secret],
             now_ms: System.system_time(:millisecond),
             mono_ms: System.monotonic_time(:millisecond),
             clock_error_ms: config[:clock_error_ms]
           ) do
      result = Peer.action(grant, op, body, config)
      lab_signal(id, op, grant.claims["generation"], result)
      result
    else
      _ ->
        lab_signal(id, op, nil, {:error, :request_or_capability_denied})
        {:error, :denied}
    end
  end

  defp dispatch(_, _, _, _), do: {:error, :unsupported}

  defp lab_signal("baseline-" <> _ = id, op, generation, result) when op in ["offer", "status"] do
    if Application.get_env(:mf_preview, :lab_diagnostics, false) do
      outcome =
        case result do
          {:ok, %{"state" => "source_changed"}} -> :source_changed
          {:ok, _} -> :ok
          {:error, reason} when is_atom(reason) -> reason
          _ -> :unexpected
        end

      IO.puts("preview-diagnostic #{id} #{op} generation=#{generation} result=#{outcome}")
    end
  end

  defp lab_signal(_, _, _, _), do: :ok

  defp decode_object(bytes) do
    decoders = [
      object_start: fn _ -> %{} end,
      object_push: fn key, value, object ->
        if Map.has_key?(object, key), do: throw(:duplicate_key)
        Map.put(object, key, value)
      end,
      object_finish: fn object, parent -> {object, parent} end
    ]

    case JSON.decode(bytes, nil, decoders) do
      {value, nil, rest} when is_map(value) ->
        if String.trim(rest) == "", do: {:ok, value}, else: {:error, :invalid_json}

      _ ->
        {:error, :invalid_json}
    end
  rescue
    JSON.DecodeError -> {:error, :invalid_json}
  catch
    :duplicate_key -> {:error, :invalid_json}
  end
end
