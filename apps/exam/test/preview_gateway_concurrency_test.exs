defmodule MedFabric.Exam.PreviewGatewayConcurrencyTest do
  # Recompiles PreviewGateway with SourceBarrier and owns its named ETS table.
  use ExUnit.Case, async: false
  alias MedEx.Wire.FrameV1
  alias MedFabric.Exam.PreviewGateway, as: Gateway
  alias MedFabric.SourceBarrier, as: Barrier

  test "stale feed result and timer cannot retire or release a newer frame" do
    pid = self()
    token = make_ref()
    version = make_ref()
    worker = %{token: token, version: version, retired: false, timer: make_ref()}
    state = %{workers: %{pid => worker}}

    assert {:noreply, ^state} =
             Gateway.handle_info({:feed_done, pid, token, make_ref(), :ok}, state)

    assert {:noreply, ^state} =
             Gateway.handle_info({:feed_deadline, pid, token, make_ref()}, state)
  end

  test "late feed and signal returns do not recycle elapsed slots" do
    pid = self()
    token = make_ref()
    version = make_ref()
    timer = Process.send_after(pid, :unused_deadline, 0)
    assert_receive :unused_deadline
    worker = %{token: token, version: version, retired: false, timer: timer, ref: make_ref()}
    signal = %{owner: pid, retired: false, timer: timer, ref: make_ref()}
    state = %{workers: %{pid => worker}, signals: %{token => signal}, owners: %{}}

    assert {:noreply, ^state} = Gateway.handle_info({:feed_done, pid, token, version, :ok}, state)

    assert {:reply, {:error, :request_cleanup_unknown}, ^state} =
             Gateway.handle_call({:signal_returned, token}, {pid, make_ref()}, state)

    assert {:noreply, ^state} =
             Gateway.handle_info({:DOWN, make_ref(), :process, pid, :normal}, state)
  end

  for disposition <- [:resume, :kill] do
    test "retired source rejects publisher after membership lookup: #{disposition}" do
      path = gateway_source()
      needle = "    t = now()\n\n    case :ets.lookup(@slots, token) do"

      patched =
        "    t = now()\n\n    case MedFabric.SourceBarrier.after_call(:membership, :ets.lookup(@slots, token)) do"

      disposition = unquote(disposition)

      Barrier.with_source(Gateway, path, [{needle, patched}], fn ->
        start_supervised!({Gateway, {%{}, %{feed_workers: 1, signal_workers: 1}}})

        binding = %{
          id: "a18-gateway",
          source_kind: :device,
          profile: "paired_exam",
          generation: 1,
          connection: "connection"
        }

        spec = %{
          encoding: :s16le,
          sample_rate: {48_000, 1},
          channels: [%{}],
          source_epoch: 0,
          descriptor_ref: String.duplicate("a", 64)
        }

        {:ok, registration} = Gateway.register(%{}, binding, spec, self())

        {:ok, raw} =
          FrameV1.encode(%FrameV1{
            stream_number: 3,
            source_epoch: 0,
            config_epoch: 0,
            sequence: 0,
            first_sample: 0,
            sample_count: 960,
            payload: :binary.copy(<<0>>, 1_920)
          })

        {publisher, monitor} =
          spawn_monitor(fn ->
            receive do
              :run -> Gateway.feed(registration, raw)
            end
          end)

        Barrier.arm(:membership, publisher)
        send(publisher, :run)
        assert_receive {:media_barrier, ^publisher, :membership, token, [_]}, 1_000
        :ok = Gateway.unregister(registration)
        assert :sys.get_state(Gateway).keys == %{}
        Barrier.disarm()
        finish_publisher(disposition, publisher, token)
        assert_receive {:DOWN, ^monitor, :process, ^publisher, _}, 1_000
        state = :sys.get_state(Gateway)
        assert :ets.tab2list(Gateway.Slots) == []
        assert state.queue == []
        stop_supervised!(Gateway)
      end)
    end
  end

  test "the sweep recovers a live slot when its publisher dies before notifying Gateway" do
    path = gateway_source()
    wake = "send(__MODULE__, {:ready, token})"
    replacement = "MedFabric.SourceBarrier.before_call(:wake, fn -> #{wake} end)"

    Barrier.with_source(Gateway, path, [{wake, replacement}], fn ->
      start_supervised!({Gateway, {%{}, %{feed_workers: 1, signal_workers: 1}}})

      bind = %{
        id: "wake",
        source_kind: :device,
        profile: "paired_exam",
        generation: 1,
        connection: "conn"
      }

      spec = %{
        encoding: :s16le,
        sample_rate: {48_000, 1},
        channels: [%{}],
        source_epoch: 0,
        descriptor_ref: "digest"
      }

      {:ok, token} = Gateway.register(%{}, bind, spec, self())

      {:ok, raw} =
        FrameV1.encode(%FrameV1{
          stream_number: 3,
          source_epoch: 0,
          config_epoch: 0,
          sequence: 0,
          first_sample: 0,
          sample_count: 960,
          payload: :binary.copy(<<0>>, 1920)
        })

      [worker] = Map.keys(:sys.get_state(Gateway).workers)
      true = :erlang.suspend_process(worker)
      gateway = Process.whereis(Gateway)
      :sys.suspend(gateway)

      {pid, ref} =
        spawn_monitor(fn ->
          receive do
            :publish -> Gateway.feed(token, raw)
          end
        end)

      Barrier.arm(:wake, pid)
      send(pid, :publish)
      assert_receive {:media_barrier, ^pid, :wake, _, :before}, 1_000
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert :ets.lookup_element(Gateway.Slots, token, 9)
      :erlang.trace(gateway, true, [:receive])
      :sys.resume(gateway)
      assert_receive {:trace, ^gateway, :receive, :recover_wakes}, 1_000
      :sys.get_state(gateway)
      refute :ets.lookup_element(Gateway.Slots, token, 9)
      assert :ets.lookup_element(Gateway.Slots, token, 8) == nil
      stop_supervised!(Gateway)
    end)
  end

  test "registration churn bounds actual slots, latest frames, wake queue and retired worker rows" do
    start_supervised!({Gateway, {%{}, %{feed_workers: 1, signal_workers: 1}}})
    [worker] = Map.keys(:sys.get_state(Gateway).workers)
    true = :erlang.suspend_process(worker)

    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: 3,
        source_epoch: 0,
        config_epoch: 0,
        sequence: 0,
        first_sample: 0,
        sample_count: 960,
        payload: :binary.copy(<<0>>, 1_920)
      })

    for cycle <- 1..12 do
      tokens =
        for index <- 1..64 do
          bind = %{
            id: "churn-#{cycle}-#{index}",
            source_kind: :device,
            profile: "paired_exam",
            generation: 1,
            connection: "connection"
          }

          spec = %{
            encoding: :s16le,
            sample_rate: {48_000, 1},
            channels: [%{}],
            source_epoch: 0,
            descriptor_ref: String.duplicate("a", 64)
          }

          {:ok, token} = Gateway.register(%{}, bind, spec, self())
          token
        end

      for token <- tokens, _ <- 1..4, do: assert(:ok == Gateway.feed(token, raw))
      state = :sys.get_state(Gateway)
      rows = :ets.tab2list(Gateway.Slots)
      latest_count = Enum.count(rows, &(elem(&1, 7) != nil))
      ready_count = Enum.count(rows, &(elem(&1, 8) == true))
      assert length(rows) == 64 and latest_count <= 64 and ready_count <= 64
      assert length(state.queue) <= 64 and map_size(state.workers) == 1
      for token <- tokens, do: Gateway.unregister(token)
      assert :sys.get_state(Gateway).keys == %{}
      assert :ets.tab2list(Gateway.Slots) == []
    end

    stop_supervised!(Gateway)
    refute Process.alive?(worker)
  end

  defp gateway_source do
    case System.get_env("MF_FAULT_SOURCE_ROOT") do
      nil -> Gateway.module_info(:compile) |> Keyword.fetch!(:source) |> to_string()
      root -> Path.join(root, "apps/exam/lib/mf_exam/preview_gateway.ex")
    end
  end

  defp finish_publisher(:resume, publisher, token), do: send(publisher, {:media_continue, token})
  defp finish_publisher(:kill, publisher, _token), do: Process.exit(publisher, :kill)
end
