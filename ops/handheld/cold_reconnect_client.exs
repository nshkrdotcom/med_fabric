# This diagnostic uses the production Handheld transport and reply deadline.
# It drives one replay frame explicitly to measure the first confirmed ACK.
defmodule MedFabric.Acceptance.ColdReconnectClient do
  @moduledoc false
  alias MedEx.{Receipt, Serialization}
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{Paired, Session, Transport}

  def run(mode, path) do
    config = path |> File.read!() |> JSON.decode!()
    spool = Path.join(config["spool_root"], config["acquisition"])

    case mode do
      "describe" -> write!(spool, "cold-hello.json", hello(config))
      "open" -> measure!(config, spool)
    end
  end

  defp hello(config) do
    descriptors =
      Map.new(Paired.sources(config), fn {name, {_, spec}} ->
        {name, Serialization.to_map(spec)}
      end)

    Map.merge(Map.take(config, ~w(acquisition encounter boot profile)), %{
      "api_revision" => 3,
      "descriptors" => descriptors,
      "max_credit_frames" => 16,
      "max_credit_bytes" => 262_144
    })
  end

  defp measure!(config, spool) do
    %{"receipt" => expected} =
      spool |> Path.join("cold-prefix.json") |> File.read!() |> JSON.decode!()

    {:ok, prior} = Receipt.parse(expected)
    {:ok, control} = Transport.connect(config, "control", now() + 6_000)

    try do
      admitted_at = now()

      {:ok, %{"type" => "admitted", "phase" => "capturing", "binding" => binding} = admission} =
        Transport.request_until(control, "hello", hello(config), admitted_at + 6_000)

      "2" = binding["generation"]
      hub = :ets.new(:cold_open, [:set])
      cap = admitted_at + admission["authority_ms"]
      :ets.insert(hub, {:authority, binding, cap})
      write!(spool, "cold-open.json", open!(config, hub, admission, {cap, prior, expected}))
    after
      Transport.close(control)
    end
  end

  defp open!(config, hub, admission, {cap, prior, expected}) do
    binding = admission["binding"]
    {:ok, deadline} = Session.open_deadline(hub, binding, cap, now())
    started = tick()
    {{:ok, socket}, tls_ready, websocket_ready} = connect!(config, deadline)

    try do
      fields = %{
        "binding" => binding,
        "lease" => admission["lease"],
        "acquisition" => binding["acquisition"],
        "generation" => binding["generation"],
        "stream" => "audio",
        "descriptor_ref" => prior.descriptor_ref,
        "max_credit_frames" => admission["credit_frames"],
        "max_credit_bytes" => admission["credit_bytes"]
      }

      {:ok, %{"type" => "durable", "receipt" => open_receipt, "handoff" => handoff} = reply} =
        Transport.request_until(socket, "open_stream", fields, deadline)

      :ok = Session.validate_open_reply(hub, binding, deadline, reply, now())
      accepted = tick()
      %{"previous" => ^expected, "imported" => ^expected, "successor" => ^open_receipt} = handoff
      {:ok, current} = Receipt.parse(open_receipt)
      true = prior.fence != current.fence
      true = cursor(prior) == cursor(current)
      receipt = replay!(socket, current, reply["binding"], cap)

      %{
        tls_us: tls_ready - started,
        websocket_us: websocket_ready - tls_ready,
        open_request_and_validation_us: accepted - websocket_ready,
        accepted_us: accepted - started,
        first_durable_ack_us: tick() - started,
        original_open_allowance_ms: 6_000,
        receipt: Receipt.to_map(receipt)
      }
    after
      Transport.close(socket)
    end
  end

  defp connect!(config, deadline) do
    tracer = spawn_link(fn -> trace_connection() end)
    functions = [{:gun, :await_up, 2}, {:gun, :await, 3}]

    Enum.each(functions, &:erlang.trace_pattern(&1, [{:_, [], [{:return_trace}]}], []))
    1 = :erlang.trace(self(), true, [:call, :monotonic_timestamp, {:tracer, tracer}])
    result = Transport.connect(config, "stream", deadline)
    1 = :erlang.trace(self(), false, [:call])
    Enum.each(functions, &:erlang.trace_pattern(&1, false, []))

    case result do
      {:ok, _} ->
        receive do
          {^tracer, up, upgraded} -> {result, up, upgraded}
        after
          1_000 -> raise "Missing TLS or WebSocket timing"
        end

      error ->
        raise "Cold stream connection failed: #{inspect(error)}"
    end
  end

  defp trace_connection do
    receive do
      {:trace_ts, caller, :return_from, {:gun, :await_up, 2}, {:ok, :http}, up} ->
        receive do
          {:trace_ts, ^caller, :return_from, {:gun, :await, 3}, {:upgrade, _, _}, upgraded} ->
            send(caller, {self(), micros(up), micros(upgraded)})
        end
    end
  end

  defp replay!(socket, current, binding, cap) do
    {sequence, sample} = cursor(current)

    {:ok, bytes} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: 0,
        config_epoch: 0,
        sequence: sequence,
        first_sample: sample,
        sample_count: 960,
        payload: :binary.copy(<<1, 0>>, 960)
      })

    :ok = Transport.send_frame(socket, {:binary, bytes})

    {:ok, %{"type" => "durable", "receipt" => raw}} =
      Transport.request_until(socket, "checkpoint", %{"binding" => binding}, cap)

    {:ok, receipt} = Receipt.parse(raw)

    :ok =
      Receipt.committed_successor(current, receipt, %{
        next_sequence: sequence + 1,
        next_sample: sample + 960
      })

    receipt
  end

  defp cursor(receipt), do: {receipt.durable_sequence, receipt.durable_sample}
  defp now, do: System.monotonic_time(:millisecond)
  defp tick, do: System.monotonic_time(:microsecond)
  defp micros(timestamp), do: System.convert_time_unit(timestamp, :native, :microsecond)

  defp write!(spool, name, value) do
    File.write!(Path.join(spool, name), JSON.encode_to_iodata!(value), [:exclusive, :sync])
  end
end

[mode, path] = System.argv()
MedFabric.Acceptance.ColdReconnectClient.run(mode, path)
