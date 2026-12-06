Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.EffectIsolationTest do
  # Pauses the actual SDK chunk fsync in a separately identified test build.
  use ExUnit.Case, async: false
  alias MedEx.Storage.File, as: Storage
  alias MedEx.Wire.FrameV1
  alias MedFabric.Exam.{AcquisitionIngress, AcquisitionWire, IntegrationFixtures}
  alias MedFabric.ExamWeb.AcquisitionSocket
  alias MedFabric.SourceBarrier
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.{DeviceSessions, Encounters}
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "paused ECG fsync leaves heartbeat, sibling audio and independent control runnable", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, hello} = IntegrationFixtures.device(c)
    independent = independent_acquisition(c)
    needle = ":ok <- :file.sync(s.fd),"

    replacement =
      ":ok <- MedFabric.SourceBarrier.before(:chunk_sync, fn -> :file.sync(s.fd) end),"

    SourceBarrier.with_source(Storage, [{needle, replacement}], fn ->
      audio = socket_worker(c, bind, "audio", hello["descriptors"]["audio"]["descriptor_ref"])
      ecg = socket_worker(c, bind, "ecg", hello["descriptors"]["ecg"]["descriptor_ref"])
      SourceBarrier.arm(:chunk_sync, ecg.writer)
      assert {:ok, _} = request(ecg, {:binary, frame(2)})
      checkpoint = request_async(ecg, {:text, "checkpoint", %{}})
      assert_receive {:fabric_barrier, writer, :chunk_sync, token, :before}, 3_000
      assert writer == ecg.writer

      try do
        # Execute the actual endpoint renewal plus command-poll/reply path.
        assert {:push, {:text, heartbeat}, _} = heartbeat(c, bind)
        assert JSON.decode!(heartbeat)["type"] == "heartbeat_reply"
        assert {:ok, _} = request(audio, {:binary, frame(1)})
        assert {:push, {:text, audio_ack}, _} = request(audio, {:text, "checkpoint", %{}})
        assert JSON.decode!(audio_ack)["receipt"]["durable_sample"] == "2"
        assert {:ok, %{remaining_ms: remaining}} = S.heartbeat(c.db, independent, "independent")
        assert remaining > 0
        refute_received {:socket_result, _, ^checkpoint, _}

        # Urgent authority changes finish while the admitted physical work waits.
        assert {:ok, :ok} =
                 DeviceSessions.revoke(c.db, "encounter", "gateway", "paired_exam", "clinician")

        assert {:error, _} =
                 S.authorize_effect(
                   c.effect_db,
                   bind,
                   ecg.receipt.fence,
                   :checkpoint,
                   ecg.receipt,
                   now() + 2_000
                 )

        send(writer, {:fabric_continue, token})
        assert_receive {:socket_result, ecg_socket, ^checkpoint, result}, 3_000
        assert ecg_socket == ecg.pid
        assert match?({:stop, :normal, 1008, {:text, "acquisition_request_denied"}, _}, result)
        # The historical commit is projected, but the revoked socket earns no ACK.
        assert [[%{"durable_sample" => "2"}]] =
                 S.rows(c.db, "SELECT receipt FROM stream_attempts WHERE fence=$1", [
                   ecg.receipt.fence
                 ])
      after
        send(writer, {:fabric_continue, token})
        stop_worker(ecg)
        stop_worker(audio)
      end
    end)
  end

  for ending <- [:revoked_browser, :expired_connection] do
    test "#{ending} suppresses a delayed endpoint ACK after actual physical commit", %{
      tmp_dir: root
    } do
      c = IntegrationFixtures.context(root)
      {bind, spec, _, principal} = IntegrationFixtures.browser(c)
      needle = ":ok <- :file.sync(s.fd),"

      patched =
        ":ok <- MedFabric.SourceBarrier.before(:late_ack_sync, fn -> :file.sync(s.fd) end),"

      SourceBarrier.with_source(Storage, [{needle, patched}], fn ->
        socket = socket_worker(c, bind, "audio", spec.descriptor_ref, principal)
        SourceBarrier.arm(:late_ack_sync, socket.writer)
        assert {:ok, _} = request(socket, {:binary, frame(1)})
        checkpoint = request_async(socket, {:text, "checkpoint", %{}})
        assert_receive {:fabric_barrier, writer, :late_ack_sync, token, :before}, 3_000

        try do
          case unquote(ending) do
            :revoked_browser ->
              IntegrationFixtures.mutate(
                c.db,
                "UPDATE browser_sessions SET revoked=true WHERE id=$1",
                [principal.session]
              )

            :expired_connection ->
              IntegrationFixtures.mutate(
                c.db,
                "UPDATE acquisition_sessions " <>
                  "SET expires_at=clock_timestamp()-interval '1 second' WHERE id=$1",
                [bind.id]
              )
          end

          send(writer, {:fabric_continue, token})
          assert_receive {:socket_result, pid, ^checkpoint, result}, 3_000
          assert pid == socket.pid
          assert match?({:stop, :normal, 1008, {:text, "acquisition_request_denied"}, _}, result)

          assert [[%{"durable_sample" => "2"}]] =
                   S.rows(c.db, "SELECT receipt FROM stream_attempts WHERE fence=$1", [
                     socket.receipt.fence
                   ])
        after
          send(writer, {:fabric_continue, token})
          stop_worker(socket)
        end
      end)
    end
  end

  test "socket death leaves admitted disk custody until the actual writer retires", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, hello} = IntegrationFixtures.device(c)
    needle = ":ok <- :file.sync(s.fd),"
    patched = ":ok <- MedFabric.SourceBarrier.before(:orphan_sync, fn -> :file.sync(s.fd) end),"

    SourceBarrier.with_source(Storage, [{needle, patched}], fn ->
      socket = socket_worker(c, bind, "ecg", hello["descriptors"]["ecg"]["descriptor_ref"])
      ingress_ref = Process.monitor(socket.ingress)
      SourceBarrier.arm(:orphan_sync, socket.writer)
      assert {:ok, _} = request(socket, {:binary, frame(2)})
      request_async(socket, {:text, "checkpoint", %{}})
      assert_receive {:fabric_barrier, writer, :orphan_sync, token, :before}, 3_000

      try do
        Process.exit(socket.pid, :kill)
        assert_receive {:DOWN, monitor, :process, pid, :killed}, 1_000
        assert {monitor, pid} == {socket.monitor, socket.pid}
        state = :sys.get_state(c.root_owner)
        assert state.gates[{bind.id, "ecg"}].owner == socket.ingress
        assert Map.has_key?(state.resources, socket.receipt.fence)
        assert Process.alive?(writer)
        assert {:ok, %{remaining_ms: remaining}} = S.heartbeat(c.db, bind, "orphaned")
        assert remaining > 0
        send(writer, {:fabric_continue, token})
        assert_receive {:DOWN, ^ingress_ref, :process, ingress, :normal}, 5_000
        assert ingress == socket.ingress

        assert [[%{"durable_sample" => "2"}, "quiescent"]] =
                 S.rows(
                   c.db,
                   "SELECT receipt,attempt_state FROM stream_attempts WHERE fence=$1",
                   [socket.receipt.fence]
                 )

        refute Map.has_key?(:sys.get_state(c.root_owner).resources, socket.receipt.fence)
      after
        send(writer, {:fabric_continue, token})
        if Process.alive?(socket.pid), do: stop_worker(socket)
      end
    end)
  end

  defp socket_worker(c, bind, name, descriptor, principal \\ %{kind: :device, id: "gateway"}) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        state = state(c, principal, :stream)

        state =
          if principal.kind == :browser,
            do: %{state | bind: bind, binding: wire_binding(bind), kind: :browser},
            else: state

        message = %{
          "binding" => wire_binding(bind),
          "lease" => bind.lease,
          "stream" => name,
          "descriptor_ref" => descriptor
        }

        {:push, {:text, _}, opened} = text_request(state, "open_stream", message)
        writer = :sys.get_state(opened.writer).writer
        send(parent, {:socket_opened, self(), opened.writer, writer, opened.receipt})
        socket_loop(parent, opened)
      end)

    assert_receive {:socket_opened, ^pid, ingress, writer, receipt}, 3_000
    %{pid: pid, monitor: monitor, ingress: ingress, writer: writer, receipt: receipt}
  end

  defp socket_loop(parent, state) do
    receive do
      {:request, ref, {:binary, raw}} ->
        result = AcquisitionSocket.handle_in({raw, [opcode: :binary]}, state)
        send(parent, {:socket_result, self(), ref, result})
        socket_loop(parent, result_state(result))

      {:request, ref, {:text, type, fields}} ->
        result = text_request(state, type, fields)
        send(parent, {:socket_result, self(), ref, result})
        socket_loop(parent, result_state(result))

      :stop ->
        if is_pid(state.writer) and Process.alive?(state.writer),
          do: AcquisitionIngress.call(state.writer, :retire)

        AcquisitionSocket.terminate(:normal, state)

      message ->
        result = AcquisitionSocket.handle_info(message, state)
        socket_loop(parent, result_state(result))
    end
  end

  defp result_state(result), do: elem(result, tuple_size(result) - 1)

  defp request_async(worker, operation) do
    ref = make_ref()
    send(worker.pid, {:request, ref, operation})
    ref
  end

  defp request(worker, operation) do
    ref = request_async(worker, operation)

    receive do
      {:socket_result, pid, ^ref, result} when pid == worker.pid -> result
    after
      3_000 -> flunk("eligible sibling socket did not complete before disk release")
    end
  end

  defp stop_worker(worker) do
    send(worker.pid, :stop)
    assert_receive {:DOWN, monitor, :process, pid, :normal}, 5_000
    assert {monitor, pid} == {worker.monitor, worker.pid}
  end

  defp heartbeat(c, bind) do
    s = %{
      state(c, %{kind: :device, id: "gateway"}, :control)
      | bind: bind,
        binding: wire_binding(bind)
    }

    text_request(s, "heartbeat", %{"nonce" => "paused-chunk"})
  end

  defp text_request(state, type, fields) do
    raw =
      Map.merge(
        %{
          "schema" => AcquisitionWire.schema(),
          "type" => type,
          "operation_id" => "op-" <> type,
          "binding" => state.binding
        },
        fields
      )
      |> JSON.encode!()

    AcquisitionSocket.handle_in({raw, [opcode: :text]}, state)
  end

  defp wire_binding(bind),
    do: %{
      "acquisition" => bind.id,
      "profile" => bind.profile,
      "generation" => to_string(bind.generation),
      "connection" => bind.connection
    }

  defp state(c, principal, kind),
    do: %{
      context: c,
      principal: principal,
      kind: kind,
      bind: nil,
      binding: nil,
      writer: nil,
      receipt: nil,
      ledger: nil,
      probe: nil,
      frames: 32,
      bytes: 262_144,
      max_frame_bytes: 0,
      max_payload_bytes: 0,
      max_pending_bytes: 0,
      max_pending_frames: 0,
      operation_id: nil,
      operation_fingerprint: nil,
      monitor_spec: nil,
      preview_token: nil
    }

  defp frame(number) do
    {:ok, wire} = FrameV1.decode(IntegrationFixtures.frame())
    {:ok, raw} = FrameV1.encode(%{wire | stream_number: number})
    raw
  end

  defp independent_acquisition(c) do
    assert {:ok, :ok} =
             Encounters.open(c.db, %{
               "exam" => "independent",
               "patient_actor" => "other-patient",
               "clinician_actor" => "other-clinician"
             })

    assert DeviceSessions.enroll(c.db, "plx", String.duplicate("p", 48))

    assert {:ok, :ok} =
             DeviceSessions.authorize(
               c.db,
               "independent",
               "plx",
               "plx_spot_check",
               "Synthetic spot",
               "other-clinician"
             )

    assert {:ok, bind} =
             S.admit(c.db, %{kind: :device, id: "plx"}, %{
               "api_revision" => 3,
               "acquisition" => "independent-acquisition",
               "encounter" => "independent",
               "boot" => "plx-boot",
               "profile" => "plx_spot_check",
               "descriptors" => %{}
             })

    bind
  end

  defp now, do: System.monotonic_time(:millisecond)
end
