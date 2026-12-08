defmodule MedFabric.Handheld.Transport do
  @moduledoc """
  Verified TLS and bounded revision-3 messages.
  Authentication never implies continuing acquisition authority.
  """
  alias MedFabric.Handheld.{Diagnostics, Wire}

  @replies ~w(
    admitted durable stream_closed monitor_credit heartbeat_reply command state_query
    result_saved probe recorded sealed settlement_pending finalizing verification_blocked
    integrity_blocked inventory_pending refused error
  )

  def validate_config(config) when is_map(config) do
    with value when is_binary(value) <- config["server"],
         true <- byte_size(value) <= 2048,
         {:ok, %URI{scheme: "wss", host: host, userinfo: nil, query: nil, fragment: nil} = uri} <-
           URI.new(value),
         true <- is_binary(host) and byte_size(host) in 1..253,
         true <- uri.port == nil or uri.port in 1..65_535,
         true <-
           uri.path == nil or
             (String.starts_with?(uri.path, "/") and
                not String.contains?(uri.path, ["..", "\\", <<0>>])),
         credential when is_binary(credential) <- config["credential_file"],
         true <- Path.type(credential) == :absolute,
         :ok <- regular_file(credential, 4097),
         :ok <- trust_file(config["ca_file"]) do
      {:ok, uri}
    else
      _ -> {:error, :invalid_transport_configuration}
    end
  end

  def validate_config(_), do: {:error, :invalid_transport_configuration}

  def connect(config, route, deadline)
      when route in ["control", "stream", "monitor"] and is_integer(deadline) do
    with {:ok, _} <- remaining(deadline),
         {:ok, uri} <- validate_config(config),
         {:ok, bytes, _} <-
           MedEx.Storage.File.read_bounded_regular_file(config["credential_file"], 4097),
         {:ok, _} <- remaining(deadline),
         credential = String.trim(bytes),
         true <- byte_size(credential) in 16..4096 do
      tls = [
        verify: :verify_peer,
        server_name_indication: String.to_charlist(uri.host),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]

      trust =
        if config["ca_file"],
          do: [cacertfile: String.to_charlist(config["ca_file"])],
          else: [cacerts: :public_key.cacerts_get()]

      case open_socket(uri, tls ++ trust, deadline) do
        {:ok, pid} ->
          upgrade(pid, uri, route, credential, deadline)

        {:error, :timeout} ->
          {:error, :timeout}

        failure ->
          Diagnostics.warning("connect_#{route}", failure)
          {:error, :connect_failed}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_credential}
    end
  catch
    :exit, reason ->
      Diagnostics.warning("connect_#{route}", reason, __STACKTRACE__)
      {:error, :disconnected}
  end

  def connect(_, _, _), do: {:error, :invalid_route}

  defp open_socket(uri, tls, deadline) do
    with {:ok, wait} <- remaining(deadline) do
      :gun.open(String.to_charlist(uri.host), uri.port || 443, %{
        transport: :tls,
        tls_opts: tls,
        protocols: [:http],
        retry: 0,
        connect_timeout: min(5_000, wait)
      })
    end
  end

  defp upgrade(pid, uri, route, credential, deadline) do
    result =
      try do
        with {:ok, wait} <- remaining(deadline),
             {:ok, :http} <- :gun.await_up(pid, min(5_000, wait)),
             {:ok, _} <- remaining(deadline),
             ref =
               :gun.ws_upgrade(
                 pid,
                 String.trim_trailing(uri.path || "", "/") <> "/api/device/v1/" <> route,
                 [{"authorization", "Bearer " <> credential}]
               ),
             {:ok, wait} <- remaining(deadline),
             {:upgrade, ["websocket"], _} <- :gun.await(pid, ref, min(5_000, wait)),
             {:ok, _} <- remaining(deadline) do
          {:ok, {pid, ref}}
        else
          {:error, :timeout} ->
            {:error, :timeout}

          {:response, _, status, _} when is_integer(status) and status in 100..599 ->
            Diagnostics.warning("upgrade_http_#{status}", :upgrade_failed)
            {:error, :upgrade_failed}

          failure ->
            Diagnostics.warning("upgrade", failure)
            {:error, :upgrade_failed}
        end
      catch
        :exit, reason ->
          Diagnostics.warning("upgrade", reason, __STACKTRACE__)
          {:error, :disconnected}
      end

    if match?({:error, _}, result), do: close({pid, nil})
    result
  end

  def send_json(socket, type, body) do
    with {:ok, bytes} <- Wire.encode(type, body), do: send_frame(socket, {:text, bytes})
  end

  def send_frame({pid, ref}, {:binary, bytes})
      when is_binary(bytes) and byte_size(bytes) <= 65_584,
      do: :gun.ws_send(pid, ref, {:binary, bytes})

  def send_frame({pid, ref}, {:text, bytes}) when is_binary(bytes) and byte_size(bytes) <= 16_384,
    do: :gun.ws_send(pid, ref, {:text, bytes})

  def send_frame(_, _), do: {:error, :message_limit}

  def recv({pid, ref}, timeout \\ 6_000) do
    case :gun.await(pid, ref, timeout) do
      {:ws, {:text, bytes}} when byte_size(bytes) <= 16_384 -> decode_reply(bytes)
      {:ws, {:close, 1008, _}} -> {:error, :denied}
      {:error, :timeout} -> {:error, :timeout}
      {:error, reason} -> disconnected("receive", reason)
      {:ws, {:close, 1011, _}} -> disconnected("receive", :reconcile_required)
      _ -> {:error, :disconnected}
    end
  catch
    :exit, reason ->
      Diagnostics.warning("receive", reason, __STACKTRACE__)
      {:error, :disconnected}
  end

  defp decode_reply("acquisition_request_denied"), do: {:error, :denied}
  defp decode_reply(bytes), do: Wire.decode(bytes, @replies)

  def recv_event({pid, ref}, spool, token, timeout) do
    receive do
      {:spool_ready, ^spool, ^token} ->
        :source_ready

      {:spool_ready, _, _} ->
        :stale_wake

      {:gun_ws, ^pid, ^ref, {:text, raw}} ->
        decode_reply(raw)

      {:gun_ws, ^pid, ^ref, {:close, 1008, _}} ->
        {:error, :denied}

      {:gun_ws, ^pid, ^ref, {:close, 1011, _}} ->
        disconnected("stream_close", :reconcile_required)

      {:gun_ws, ^pid, ^ref, _} ->
        {:error, :disconnected}

      {:gun_down, ^pid, _, reason, _} ->
        disconnected("stream_down", reason)

      {:gun_error, ^pid, _, reason} ->
        disconnected("stream_error", reason)

      {:gun_error, ^pid, reason} ->
        disconnected("connection_error", reason)

      {:DOWN, _, :process, ^spool, reason} ->
        Diagnostics.warning("spool_owner_lost", reason)
        {:error, :spool_owner_lost}

      :stop ->
        :source_ready
    after
      timeout -> {:error, :authority_or_transport_deadline}
    end
  end

  defp disconnected(stage, reason) do
    Diagnostics.warning(stage, reason)
    {:error, :disconnected}
  end

  def recv_nowait(socket), do: recv(socket, 0)

  def request(socket, type, body \\ %{}, timeout \\ 6_000) do
    request_until(socket, type, body, now() + timeout)
  end

  @doc "Use the caller's original local cutoff for send, receive and reply acceptance."
  def request_until(socket, type, body, deadline) when is_integer(deadline) do
    operation = Map.get(body, "operation_id", operation_id())
    fields = Map.put(body, "operation_id", operation)

    with {:ok, _} <- remaining(deadline),
         :ok <- send_json(socket, type, fields),
         {:ok, reply} <- correlated_reply(socket, operation, deadline) do
      {:ok, reply}
    else
      error ->
        stage = if Map.has_key?(Wire.specification().source, type), do: type, else: "invalid"
        Diagnostics.warning("request_#{stage}", error)
        error
    end
  end

  @doc false
  def remaining(deadline, current \\ System.monotonic_time(:millisecond))
      when is_integer(deadline) and is_integer(current) do
    if current < deadline, do: {:ok, deadline - current}, else: {:error, :timeout}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp correlated_reply(socket, operation, deadline) do
    with {:ok, time_left} <- remaining(deadline),
         {:ok, reply} <- recv(socket, time_left) do
      match_reply(socket, operation, deadline, reply)
    end
  end

  defp match_reply(_socket, operation, deadline, %{"operation_id" => operation} = reply) do
    with {:ok, _} <- remaining(deadline), do: {:ok, reply}
  end

  defp match_reply(socket, operation, deadline, %{"type" => "durable"} = reply)
       when not is_map_key(reply, "operation_id"),
       do: correlated_reply(socket, operation, deadline)

  defp match_reply(_, _, _, _), do: {:error, :stale_operation}

  def operation_id, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  def close({pid, _}) do
    ref = Process.monitor(pid)

    try do
      :gun.close(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :shutdown] -> :ok
        {:DOWN, ^ref, :process, ^pid, _} -> throw(:connection_retirement_unconfirmed)
      after
        5_000 -> throw(:connection_retirement_unconfirmed)
      end
    catch
      :exit, _ -> throw(:connection_retirement_unconfirmed)
    after
      Process.demonitor(ref, [:flush])
    end
  end

  defp regular_file(path, limit) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size >= 1 and size <= limit -> :ok
      _ -> {:error, :invalid_file}
    end
  end

  defp trust_file(nil), do: :ok

  defp trust_file(path) when is_binary(path) do
    if Path.type(path) == :absolute,
      do: regular_file(path, 4_194_304),
      else: {:error, :invalid_ca}
  end

  defp trust_file(_), do: {:error, :invalid_ca}
end
