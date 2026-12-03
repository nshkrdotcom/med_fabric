defmodule MedFabric.Handheld.Monitor do
  @moduledoc "Optional disposable latest-batch rendition; command persistence belongs to DeviceControl."
  use GenServer, restart: :temporary
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{Diagnostics, Spool}

  def start_link({config, boot, table}) do
    case GenServer.start_link(__MODULE__, {self(), config, boot, table}) do
      {:error, {:shutdown, reason}} -> {:error, reason}
      result -> result
    end
  end

  def format_status(status), do: Diagnostics.format_status(status)

  def init({caller, config, boot, table}) do
    case register_monitor(table) do
      :ok ->
        {:ok, %{config: config, boot: boot, table: table, trace_bytes: trace_size(config)}}

      {:error, reason} ->
        Process.unlink(caller)
        {:stop, {:shutdown, reason}}
    end
  end

  defp register_monitor(table) do
    :ets.insert(table, {:monitor_owner, self()})
    :ok
  rescue
    ArgumentError -> {:error, :session_unavailable}
  end

  def offer(pid, table, batch) when is_pid(pid) and is_list(batch) and length(batch) in 1..5 do
    if Process.alive?(pid) and
         Enum.all?(batch, fn
           {_, bytes, _, _} -> is_binary(bytes) and byte_size(bytes) <= 1968
           _ -> false
         end) do
      :ets.insert(table, {:monitor_batch, System.monotonic_time(:millisecond), batch})
      if :ets.insert_new(table, {:monitor_wake, true}), do: send(pid, :latest)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def offer(_, _, _), do: :ok

  def handle_info(message, state),
    do: Diagnostics.protect("monitor", state, fn -> dispatch_info(message, state) end)

  defp dispatch_info(:latest, state) do
    :ets.delete(state.table, :monitor_wake)

    case :ets.take(state.table, :monitor_batch) do
      [{:monitor_batch, at, batch}] -> {:noreply, process_batch(state, at, batch)}
      _ -> {:noreply, state}
    end
  end

  defp dispatch_info(_, state), do: {:noreply, state}

  defp process_batch(state, at, batch) do
    if System.monotonic_time(:millisecond) - at <= 200 do
      {frames, state} = Enum.map_reduce(batch, state, &encode_monitor_frame/2)
      publish_latest(state.table, at, Enum.reject(frames, &is_nil/1))
      state
    else
      state
    end
  end

  defp encode_monitor_frame({_, raw, _, _}, state) do
    case derive(raw, state) do
      {:ok, encoded, trace} -> {encoded, append_trace(state, trace)}
      :drop -> {nil, state}
    end
  end

  defp publish_latest(_table, _at, []), do: :ok

  defp publish_latest(table, at, frames) do
    :ets.insert(table, {:latest, make_ref(), at, frames})

    case :ets.lookup(table, :monitor_transport) do
      [{:monitor_transport, pid}] ->
        if :ets.insert_new(table, {:monitor_transport_wake, true}), do: send(pid, :monitor_ready)

      _ ->
        :ok
    end
  end

  defp derive(raw, state) do
    with {:ok, %{stream_number: 1, sample_count: 960, payload: payload} = frame} <-
           FrameV1.decode(raw),
         true <- byte_size(payload) == 1920,
         [{:derived_config, boot, epoch, gain, first}] <-
           :ets.lookup(state.table, :derived_config),
         true <- boot == state.boot and frame.first_sample >= first,
         false <- boundary_pending?(state.table, frame.first_sample),
         pcm = transform(payload, gain),
         {:ok, encoded} <-
           FrameV1.encode(%{
             frame
             | stream_number: 3,
               config_epoch: String.to_integer(epoch),
               payload: pcm
           }) do
      {:ok, encoded,
       %{
         "first" => frame.first_sample,
         "count" => frame.sample_count,
         "epoch" => epoch,
         "sha256" => MedEx.Serialization.sha256(pcm)
       }}
    else
      _ -> :drop
    end
  end

  defp boundary_pending?(table, first) do
    case :ets.lookup(table, :control) do
      [{:control, _, _, _, _, :apply, %{first_sample: boundary}}] -> first >= boundary
      _ -> false
    end
  end

  defp trace_size(%{"trace_monitor" => true, "spool" => root}) do
    case File.lstat(Path.join(root, "monitor-truth.jsonl")) do
      {:ok, %{type: :regular, size: size}} -> size
      {:error, :enoent} -> 0
      _ -> 1_048_576
    end
  end

  defp trace_size(_), do: 0

  defp append_trace(%{config: %{"trace_monitor" => true}} = state, trace) do
    limit =
      case state.config["trace_limit_bytes"] || 1_048_576 do
        value when is_integer(value) and value in 0..1_048_576 -> value
        _ -> 0
      end

    bytes = JSON.encode!(trace) <> "\n"

    if state.trace_bytes + byte_size(bytes) <= limit and
         Spool.append_trace(state.config["spool_owner"], bytes) == :ok,
       do: %{state | trace_bytes: state.trace_bytes + byte_size(bytes)},
       else: %{state | config: Map.put(state.config, "trace_monitor", false)}
  end

  defp append_trace(state, _), do: state

  def transform(bytes, "unity"), do: bytes

  def transform(bytes, "half"),
    do:
      for(<<value::little-signed-16 <- bytes>>,
        into: <<>>,
        do: <<div(value, 2)::little-signed-16>>
      )

  def terminate(_, state) do
    for key <- [:monitor_owner, :monitor_batch, :monitor_wake], do: :ets.delete(state.table, key)
    :ok
  rescue
    # The Session owns ETS and may already have exited before its children.
    ArgumentError -> :ok
  end
end
