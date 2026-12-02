# Run explicitly in an isolated Exam VM:
# mix test test/characterization/preview_gateway_faults.exs
Code.require_file("../../../preview/test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.PreviewGatewayFaults do
  use ExUnit.Case, async: false
  alias MedFabric.MediaSourceBarrier, as: Barrier
  alias MedFabric.Exam.PreviewGateway, as: Gateway
  alias MedEx.Wire.FrameV1
  @root Path.expand("../../../..", __DIR__)

  for disposition <- [:resume, :kill] do
    test "retired source rejects publisher after membership lookup: #{disposition}" do
      path = Barrier.source("apps/exam/lib/mf_exam/preview_gateway.ex", @root)
      needle = ":ets.lookup(@slots, token)"
      # There are several lookups elsewhere: target this complete with clause.
      anchor = "with [{^token, _key, _bind, spec, _owner, expires}] <- #{needle},"
      patched = "with [{^token, _key, _bind, spec, _owner, expires}] <- " <>
        "MedFabric.MediaSourceBarrier.after_call(:membership, #{needle}),"
      Barrier.with_source(Gateway, path, [{anchor, patched}], fn ->
        start_supervised!({Gateway, {%{}, %{feed_workers: 1, signal_workers: 1}}})
        binding = %{id: "a18-gateway", source_kind: :device, profile: "paired_exam",
          generation: 1, connection: "connection"}
        spec = %{encoding: :s16le, sample_rate: {48_000, 1}, channels: [%{}],
          source_epoch: 0, descriptor_ref: String.duplicate("a", 64)}
        {:ok, registration} = Gateway.register(%{}, binding, spec, self())
        {:ok, raw} = FrameV1.encode(%FrameV1{stream_number: 3, source_epoch: 0,
          config_epoch: 0, sequence: 0, first_sample: 0, sample_count: 960,
          payload: :binary.copy(<<0>>, 1_920)})
        {publisher, monitor} = spawn_monitor(fn ->
          receive do
            :run -> Gateway.feed(registration, raw)
          end
        end)
        Barrier.arm(:membership, publisher)
        send(publisher, :run)
        assert_receive {:media_barrier, ^publisher, :membership, token, [_]}, 1_000
        :ok = Gateway.unregister(registration)
        assert :sys.get_state(Gateway).keys == %{}
        if unquote(disposition) == :resume,
          do: send(publisher, {:media_continue, token}),
          else: Process.exit(publisher, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^publisher, _}, 1_000
        Barrier.disarm()
        :sys.get_state(Gateway)
        latest = :ets.tab2list(Gateway.Latest)
        ready = :ets.tab2list(Gateway.Ready)
        Barrier.record("gateway_#{unquote(disposition)}", %{latest: length(latest), wakes: length(ready)})
        assert latest == []
        assert ready == []
        stop_supervised!(Gateway)
      end)
    end
  end

  test "registration churn bounds actual latest wake queue and retired worker rows" do
    path = Barrier.source("apps/exam/lib/mf_exam/preview_gateway.ex", @root)
    Barrier.with_source(Gateway, path, [], fn ->
      start_supervised!({Gateway, {%{}, %{feed_workers: 1, signal_workers: 1}}})
      [worker] = Map.keys(:sys.get_state(Gateway).workers)
      true = :erlang.suspend_process(worker)
      # The real worker is held before any authorization/HTTP work. Its real
      # deadline may kill and quarantine it; registration capacity stays bounded.
      {:ok, raw} = FrameV1.encode(%FrameV1{stream_number: 3, source_epoch: 0,
        config_epoch: 0, sequence: 0, first_sample: 0, sample_count: 960,
        payload: :binary.copy(<<0>>, 1_920)})
      high = Enum.reduce(1..12, %{slots: 0, latest: 0, wakes: 0, queued: 0, workers: 0}, fn cycle, high ->
        tokens = for index <- 1..64 do
          bind = %{id: "churn-#{cycle}-#{index}", source_kind: :device,
            profile: "paired_exam", generation: 1, connection: "connection"}
          spec = %{encoding: :s16le, sample_rate: {48_000, 1}, channels: [%{}],
            source_epoch: 0, descriptor_ref: String.duplicate("a", 64)}
          {:ok, token} = Gateway.register(%{}, bind, spec, self())
          token
        end
        for token <- tokens, _ <- 1..4, do: assert(:ok == Gateway.feed(token, raw))
        state = :sys.get_state(Gateway)
        measured = %{slots: :ets.info(Gateway.Slots, :size),
          latest: :ets.info(Gateway.Latest, :size), wakes: :ets.info(Gateway.Ready, :size),
          queued: length(state.queue), workers: map_size(state.workers)}
        assert measured.slots == 64 and measured.latest <= 64 and measured.wakes <= 64
        assert measured.queued <= 64 and measured.workers == 1
        for token <- tokens, do: Gateway.unregister(token)
        assert :sys.get_state(Gateway).keys == %{}
        assert :ets.tab2list(Gateway.Slots) == []
        assert :ets.tab2list(Gateway.Latest) == []
        assert :ets.tab2list(Gateway.Ready) == []
        Map.new(high, fn {key, value} -> {key, max(value, Map.fetch!(measured, key))} end)
      end)
      Barrier.record("gateway_churn_high_water", Map.put(high, :cycles, 12))
      stop_supervised!(Gateway)
      refute Process.alive?(worker)
    end)
  end
end
