# Seed an owned cold-open lab with genuine v4 history. This phase runs outside
# the measurement window and exits before the fresh Exam host starts.
defmodule MedFabric.Acceptance.ColdReconnectSeed do
  @moduledoc false
  alias MedEx.{Receipt, Serialization, StreamWriter}
  alias MedEx.Wire.FrameV1
  alias MedFabric.Exam.{AcquisitionManifest, DeviceRootLock}
  alias MedFabric.Store.AcquisitionSessions, as: Sessions
  alias MedFabric.Store.DeviceSessions

  @groups 7_300
  @frames 12
  @samples 960

  def run(config, output) do
    System.argv(["--config", config])
    Code.require_file("../run_exam.exs", __DIR__)
    context = MedFabric.Exam.context()
    config = config |> File.read!() |> JSON.decode!()
    hello = output |> Path.join("cold-hello.json") |> File.read!() |> JSON.decode!()
    [device | _] = config["devices"]
    credential = device["credential_file"] |> File.read!() |> String.trim()
    {:ok, id} = DeviceSessions.authenticate(context.db, credential)
    {:ok, bind} = Sessions.admit(context.db, %{kind: :device, id: id}, hello)
    {:ok, descriptor} = Serialization.stream_spec(hello["descriptors"]["audio"])

    {:ok, {attempt, spec, []}} =
      Sessions.reserve_stream(context.db, bind, "audio", descriptor.descriptor_ref)

    key = {bind.id, "audio"}
    :ok = DeviceRootLock.gate(context.root_owner, key)

    :ok =
      DeviceRootLock.reserve_attempt(
        context.root_owner,
        bind.id,
        attempt.fence,
        536_870_912,
        120_000
      )

    receipt = write_prefix!(context, bind, attempt, spec)
    :ok = DeviceRootLock.attempt_quiescent(context.root_owner, attempt.fence)
    :ok = DeviceRootLock.release(context.root_owner, key)
    {:ok, :ok} = Sessions.disconnected(context.db, bind)

    true = receipt.durable_sequence == @groups * @frames
    true = receipt.durable_sample == @groups * @frames * @samples
    true = receipt.journal_generation == @groups + 1

    File.write!(
      Path.join(output, "cold-prefix.json"),
      JSON.encode_to_iodata!(%{groups: @groups, receipt: Receipt.to_map(receipt)}),
      [:exclusive, :sync]
    )
  end

  defp write_prefix!(context, bind, attempt, spec) do
    opts = [
      owner: self(),
      stream: spec,
      fence: attempt.fence,
      artifact_dir: AcquisitionManifest.attempt_dir(context, bind.id, "audio", attempt.fence),
      root_owner: context.root_owner,
      limits: Sessions.writer_limits(spec)
    ]

    {:ok, writer} = StreamWriter.start_link(opts ++ effect())
    {:ok, initial} = StreamWriter.receipt(writer, attempt.fence, 1_000)
    project!(context.db, bind, initial)

    receipt =
      Enum.reduce(0..(@groups - 1), initial, fn group, _previous ->
        if rem(group, 64) == 0 do
          {:ok, _} = Sessions.heartbeat(context.db, bind, Sessions.nonce())
        end

        first = group * @frames
        Enum.each(first..(first + @frames - 1), &push!(writer, attempt, spec, &1))
        {:ok, receipt} = StreamWriter.checkpoint(writer, attempt.fence, effect())
        receipt
      end)

    project!(context.db, bind, receipt)
    :ok = StreamWriter.retire(writer, attempt.fence, 30_000)
    receipt
  end

  defp project!(db, bind, receipt) do
    {:ok, ^receipt} =
      Sessions.scoped(
        db,
        bind,
        fn tx, _ ->
          Sessions.record_receipt(tx, receipt.fence, receipt)
        end,
        :update
      )
  end

  defp push!(writer, attempt, spec, sequence) do
    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: attempt.number,
        source_epoch: 0,
        config_epoch: 0,
        sequence: sequence,
        first_sample: sequence * @samples,
        sample_count: @samples,
        payload: :binary.copy(<<1, 0>>, @samples)
      })

    {:ok, wire} = FrameV1.decode(raw)
    {:ok, frame} = FrameV1.bind(wire, attempt.number, spec)
    {:ok, _} = StreamWriter.push(writer, attempt.fence, frame, 1_000)
  end

  defp effect do
    now = System.monotonic_time(:millisecond)
    [admit_by: now + 2_000, wait_until: now + 30_000]
  end
end

[config, output] = System.argv()
MedFabric.Acceptance.ColdReconnectSeed.run(config, output)
