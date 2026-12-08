Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.SettlementReservationTest do
  # Uses fixed host names and hot-reloads source with SourceBarrier.
  use ExUnit.Case, async: false

  alias MedFabric.Exam.{
    AcquisitionFinalizer,
    AcquisitionIngress,
    AcquisitionManifest,
    Context,
    DeviceRootLock,
    IntegrationFixtures
  }

  alias MedFabric.SourceBarrier
  alias MedFabric.Store.AcquisitionSessions, as: S
  @unit 536_870_912
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "the latest unused fence is reused before the 33-row ceiling and is charged once", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")

    for _ <- 1..32 do
      assert {:ok, {:new, row}} = reserve(c, bind.id)

      assert {:ok, _} =
               S.settlement(Context.effects(c), bind.id, fn tx, _ ->
                 S.mark_attempt(tx, row.fence, "quiescent")
               end)
    end

    assert {:ok, {:new, row}} = reserve(c, bind.id)
    before = accounting(c, bind.id)

    for _ <- 1..3 do
      assert {:ok, {:reused, reused}} = reserve(c, bind.id)
      assert reused.fence == row.fence
      assert accounting(c, bind.id) == before
    end

    assert [[33, _, _, 0]] = before

    assert {:ok, _} =
             S.settlement(Context.effects(c), bind.id, fn tx, _ ->
               S.mark_attempt(tx, row.fence, "quiescent")
             end)

    assert {:error, :closure_capacity_exhausted} = reserve(c, bind.id)
    assert :sys.get_state(c.root_owner).resources == %{}
  end

  test "two playback owners at 4U block verification across scans without charging attempts", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, hello} = IntegrationFixtures.device(c)
    {:ok, audio} = MedEx.Serialization.stream_spec(hello["descriptors"]["audio"])
    {:ok, ecg} = MedEx.Serialization.stream_spec(hello["descriptors"]["ecg"])
    {:ok, _, _} = AcquisitionIngress.open(c, bind, "audio", audio.descriptor_ref)
    first = playback(c.root_owner)
    second = playback(c.root_owner)
    {:ok, _, _} = AcquisitionIngress.open(c, bind, "ecg", ecg.descriptor_ref)
    {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    before = accounting(c, bind.id)

    for _ <- 1..3 do
      assert {:error, :verification_busy} = IntegrationFixtures.run_finalization(c, bind.id)
      assert accounting(c, bind.id) == before
      assert :sys.get_state(c.root_owner).jobs == %{}
      :ok = IntegrationFixtures.make_due(c, bind.id)
    end

    release(first)
    release(second)
    assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)
    state = :sys.get_state(c.root_owner)
    refute Map.has_key?(state.sessions, bind.id)
    refute Enum.any?(state.resources, fn {_, r} -> r.id == bind.id and r.active end)
    refute Enum.any?(state.gates, fn {{id, _}, _} -> id == bind.id end)
  end

  test "retiring one stream cannot discharge its sibling or aggregate source custody", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, hello} = IntegrationFixtures.device(c)
    {:ok, audio} = MedEx.Serialization.stream_spec(hello["descriptors"]["audio"])
    {:ok, ecg} = MedEx.Serialization.stream_spec(hello["descriptors"]["ecg"])
    assert {:ok, _, _} = AcquisitionIngress.open(c, bind, "audio", audio.descriptor_ref)
    assert {:ok, _, _} = AcquisitionIngress.open(c, bind, "ecg", ecg.descriptor_ref)
    assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    assert :ok = AcquisitionIngress.quiesce(c, bind.id, ["audio"])
    state = :sys.get_state(c.root_owner)
    refute Map.has_key?(state.gates, {bind.id, "audio"})
    assert Map.has_key?(state.gates, {bind.id, "ecg"})
    assert Enum.any?(state.resources, fn {_, r} -> r.id == bind.id and r.active end)

    assert {:error, :prior_effect_not_quiescent} =
             DeviceRootLock.source_quiescent(c.root_owner, bind.id)

    assert :ok = AcquisitionIngress.quiesce(c, bind.id, ["ecg"])
    assert :ok = DeviceRootLock.source_quiescent(c.root_owner, bind.id)
  end

  test "post-commit playback refusal reuses one durable fence on subsequent scans", %{
    tmp_dir: root
  } do
    {c, bind} = interrupted_prefix(root, memory_bytes: 3 * @unit)

    SourceBarrier.with_source(AcquisitionManifest, [reservation_barrier()], fn ->
      {worker, monitor} = job(c, bind.id)
      SourceBarrier.arm(:reservation_committed, :any)
      send(worker, :run)

      assert_receive {:fabric_barrier, physical_worker, :reservation_committed, token,
                      {:ok, {:new, row}}},
                     3_000

      first = playback(c.root_owner)
      second = playback(c.root_owner)
      before = accounting(c, bind.id)
      send(physical_worker, {:fabric_continue, token})
      assert_receive {:job_result, ^worker, {:error, :verification_busy}}, 3_000
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
      SourceBarrier.disarm()
      :ok = IntegrationFixtures.make_due(c, bind.id)

      for _ <- 1..3 do
        assert {:error, :verification_busy} = IntegrationFixtures.run_finalization(c, bind.id)
        assert accounting(c, bind.id) == before
        assert :sys.get_state(c.root_owner).resources == %{}

        assert File.lstat(AcquisitionManifest.attempt_dir(c, bind.id, "audio", row.fence)) ==
                 {:error, :enoent}

        :ok = IntegrationFixtures.make_due(c, bind.id)
      end

      release(first)
      release(second)
      assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)
      assert [[2, _, _, 0]] = accounting(c, bind.id)
    end)
  end

  test "lost reservation commit acknowledgement releases only the physically quiescent job", %{
    tmp_dir: root
  } do
    {c, bind} = interrupted_prefix(root)

    SourceBarrier.with_source(AcquisitionManifest, [reservation_barrier()], fn ->
      {worker, monitor} = job(c, bind.id)
      SourceBarrier.arm(:reservation_committed, :any)
      send(worker, :run)

      assert_receive {:fabric_barrier, physical_worker, :reservation_committed, token,
                      {:ok, {:new, row}}},
                     3_000

      before = accounting(c, bind.id)
      send(physical_worker, {:fabric_exit, token, :lost_commit_acknowledgement})
      assert_receive {:job_result, ^worker, {:error, :settlement_reservation_unconfirmed}}, 3_000
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
      assert :sys.get_state(c.root_owner).jobs == %{}
      assert :sys.get_state(c.root_owner).resources == %{}
      assert {:ok, "settlement_pending"} = S.phase(c.db, bind.id)
      SourceBarrier.disarm()
      :ok = IntegrationFixtures.make_due(c, bind.id)
      assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)
      [[rows, generation, charge, _]] = before
      assert [[^rows, ^generation, ^charge, 0]] = accounting(c, bind.id)

      assert [["terminal"]] =
               S.rows(c.db, "SELECT attempt_state FROM stream_attempts WHERE fence=$1", [
                 row.fence
               ])
    end)
  end

  test "a rolled-back reservation starts no physical work and remains retryable", %{tmp_dir: root} do
    {c, bind} = interrupted_prefix(root)

    IntegrationFixtures.mutate(
      c.db,
      "CREATE FUNCTION reject_settlement_reservation() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'synthetic reservation rollback'; END $$",
      []
    )

    IntegrationFixtures.mutate(
      c.db,
      "CREATE TRIGGER reject_settlement BEFORE INSERT ON stream_attempts FOR EACH ROW EXECUTE FUNCTION reject_settlement_reservation()",
      []
    )

    before = accounting(c, bind.id)

    for _ <- 1..3 do
      assert {:error, :settlement_reservation_unconfirmed} =
               IntegrationFixtures.run_finalization(c, bind.id)

      assert accounting(c, bind.id) == before
      assert :sys.get_state(c.root_owner).resources == %{}
      assert :sys.get_state(c.root_owner).jobs == %{}
      :ok = IntegrationFixtures.make_due(c, bind.id)
    end

    IntegrationFixtures.mutate(c.db, "DROP TRIGGER reject_settlement ON stream_attempts", [])
    assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)
  end

  for operation <- [:open, :finish], fault <- [:unsubmitted, :lost_commit_reply] do
    test "#{fault} #{operation} projection fences only the retired stream", %{tmp_dir: root} do
      c = IntegrationFixtures.context(root)
      {bind, hello} = IntegrationFixtures.device(c)
      {:ok, spec} = MedEx.Serialization.stream_spec(hello["descriptors"]["audio"])
      interrupt_prefix(c, bind, spec)
      run_id = IntegrationFixtures.arm(c, bind.id)
      operation = unquote(operation)
      fault = unquote(fault)
      condition = projection_condition(bind.id, operation)

      expected = projection_error(fault)

      {fence, before, chunk_bytes} =
        SourceBarrier.with_source(
          MedFabric.Store.AcquisitionSessions.Effects,
          projection_fault(condition, fault),
          fn ->
            assert {:retired, ^expected} = checked_run(c, bind.id, run_id)
            root_state = :sys.get_state(c.root_owner)
            assert root_state.jobs == %{}
            assert map_size(root_state.resources) == 1
            assert root_state.scopes == %{}
            assert Map.keys(root_state.gates) == [{bind.id, "audio"}]
            assert root_state.gates[{bind.id, "audio"}].poisoned

            [[fence, attempt_state, receipt]] =
              S.rows(
                c.db,
                "SELECT fence,attempt_state,receipt FROM stream_attempts WHERE acquisition_id=$1 " <>
                  "AND stream='audio' ORDER BY generation DESC LIMIT 1",
                [bind.id]
              )

            assert %{id: id, active: false} = root_state.resources[fence]
            assert id == bind.id

            chunk =
              Path.join(
                AcquisitionManifest.attempt_dir(c, bind.id, "audio", fence),
                "00000001.mec4"
              )

            assert File.regular?(chunk)
            chunk_bytes = File.read!(chunk)

            expected_state = projected_attempt_state(operation, fault)
            assert attempt_state == expected_state
            assert if(expected_state == "reserved", do: is_nil(receipt), else: is_map(receipt))

            assert [[^run_id, "settlement_pending", 0, nil, 0, 0]] = disposition(c, bind.id)
            assert {:ok, :ok} = S.finish_settlement_work(c.effect_db, bind.id, run_id, expected)
            assert [[nil, "settlement_pending", 0, nil, 0, 0]] = disposition(c, bind.id)

            assert [["capacity", 0, due]] =
                     S.rows(
                       c.db,
                       "SELECT settlement_failure_class,settlement_failures,settlement_next_due_at FROM acquisitions WHERE id=$1",
                       [bind.id]
                     )

            refute is_nil(due)
            before = accounting(c, bind.id)

            # The injected fault is specific to the old ID. A real second
            # writer and a separate finalization use the same root and SQL.
            {next, next_spec, _, _} = IntegrationFixtures.browser(c)
            interrupt_prefix(c, next, next_spec)
            assert {:ok, _} = IntegrationFixtures.run_finalization(c, next.id)
            assert {:ok, "sealed"} = S.phase(c.db, next.id)
            assert accounting(c, bind.id) == before
            assert [[nil, "settlement_pending", 0, nil, 0, 0]] = disposition(c, bind.id)
            assert :sys.get_state(c.root_owner).gates[{bind.id, "audio"}].poisoned
            assert :sys.get_state(c.root_owner).resources[fence] == root_state.resources[fence]
            assert File.read!(chunk) == chunk_bytes
            {fence, before, chunk_bytes}
          end
        )

      :ok = IntegrationFixtures.make_due(c, bind.id)
      assert {:ok, digest} = IntegrationFixtures.run_finalization(c, bind.id)
      assert {:ok, "sealed"} = S.phase(c.db, bind.id)
      assert :sys.get_state(c.root_owner).gates == %{}
      assert :sys.get_state(c.root_owner).resources == %{}
      assert [[nil, "sealed", 0, frozen_at, 1, 1]] = disposition(c, bind.id)
      refute is_nil(frozen_at)

      # The original terminal is reconciled, never replayed; an open-only
      # successor can require one fresh closure fence after prefix proof.
      [[rows, _, _, 0]] = before
      expected_rows = rows + unquote(if operation == :open, do: 1, else: 0)
      assert [[^expected_rows, _, _, 0]] = accounting(c, bind.id)

      chunk =
        Path.join(AcquisitionManifest.attempt_dir(c, bind.id, "audio", fence), "00000001.mec4")

      assert File.read!(chunk) == chunk_bytes

      assert_terminal_after_retry(c, fence, operation)

      assert [[^digest]] =
               S.rows(c.db, "SELECT digest FROM acquisition_manifests WHERE acquisition_id=$1", [
                 bind.id
               ])
    end
  end

  test "real scheduler waits for DOWN then retires projection refusal and refills in one scan", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, hello} = IntegrationFixtures.device(c)
    {:ok, spec} = MedEx.Serialization.stream_spec(hello["descriptors"]["audio"])
    interrupt_prefix(c, bind, spec)
    id = bind.id
    expected = projection_error(:unsubmitted)

    # Source fault is limited to this acquisition. The real finalizer owns
    # arm, worker launch, result/DOWN processing, finish and next due poll.
    SourceBarrier.with_source(
      MedFabric.Store.AcquisitionSessions.Effects,
      projection_fault(projection_condition(id, :finish), :unsubmitted),
      fn ->
        SourceBarrier.with_source(AcquisitionFinalizer, scheduler_barriers(id), fn ->
          SourceBarrier.arm(:scheduler_result, :any)
          SourceBarrier.arm(:scheduler_next, :any)
          SourceBarrier.arm(:scheduler_refill, :any)
          finalizer = start_supervised!({AcquisitionFinalizer, c})

          try do
            assert_receive {:fabric_barrier, worker, :scheduler_result, result_barrier, ^id},
                           10_000

            monitor = Process.monitor(worker)

            state =
              await_scheduler(finalizer, fn state ->
                Enum.any?(state.jobs, fn {_, j} -> j.result == {:retired, expected} end)
              end)

            [{ref, job}] = Map.to_list(state.jobs)
            token = job.token
            assert job.pid == worker and not job.down
            refute DeviceRootLock.verification_retired?(c.root_owner, id, worker)
            assert [[^token, "settlement_pending", 0, nil, 0, 0]] = disposition(c, id)
            root_state = :sys.get_state(c.root_owner)
            assert root_state.jobs == %{} and root_state.scopes == %{}
            [{fence, resource}] = Map.to_list(root_state.resources)
            assert %{id: ^id, active: false} = resource
            assert Map.keys(root_state.gates) == [{id, "audio"}]
            assert root_state.gates[{id, "audio"}].poisoned

            {next, next_spec, _, _} = IntegrationFixtures.browser(c)
            interrupt_prefix(c, next, next_spec)
            next_id = next.id

            # Exercise a real scan with a result but without the actual DOWN.
            # A fabricated DOWN or direct call to finish would miss this edge.
            send(finalizer, :scan)
            assert :sys.get_state(finalizer).jobs == state.jobs
            assert [[^token, "settlement_pending", 0, nil, 0, 0]] = disposition(c, id)
            assert [[nil, "settlement_pending", 0, nil, 0, 0]] = disposition(c, next_id)

            send(worker, {:fabric_continue, result_barrier})
            assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 2_000
            assert DeviceRootLock.verification_retired?(c.root_owner, id, worker)

            assert_receive {:fabric_barrier, ^finalizer, :scheduler_refill, scan_barrier,
                            {before, after_scan}},
                           5_000

            assert %{^ref => %{down: true, result: {:retired, ^expected}}} = before
            assert map_size(before) == 1
            refute Map.has_key?(after_scan, ref)
            [{new_ref, new_job}] = Map.to_list(after_scan)
            assert new_job.id == next_id
            next_worker = new_job.pid
            next_token = new_job.token
            assert new_ref != ref and next_token != token
            send(finalizer, {:fabric_continue, scan_barrier})

            assert_receive {:fabric_barrier, ^next_worker, :scheduler_next, next_barrier,
                            ^next_id},
                           2_000

            assert :sys.get_state(finalizer).jobs == after_scan
            assert [[nil, "settlement_pending", 0, nil, 0, 0]] = disposition(c, id)
            assert [[^next_token, "settlement_pending", 0, nil, 0, 0]] = disposition(c, next_id)
            assert :sys.get_state(c.root_owner).resources[fence] == resource
            assert :sys.get_state(c.root_owner).gates[{id, "audio"}].poisoned

            assert [["capacity", 0, true]] =
                     S.rows(
                       c.db,
                       "SELECT settlement_failure_class,settlement_failures," <>
                         "settlement_next_due_at>clock_timestamp() FROM acquisitions WHERE id=$1",
                       [id]
                     )

            next_monitor = Process.monitor(next_worker)
            send(next_worker, {:fabric_continue, next_barrier})
            assert_receive {:DOWN, ^next_monitor, :process, ^next_worker, :normal}, 10_000
            assert %{jobs: jobs} = await_scheduler(finalizer, &(&1.jobs == %{}))
            assert jobs == %{}
            assert {:ok, "sealed"} = S.phase(c.db, next_id)
            assert [[nil, "settlement_pending", 0, nil, 0, 0]] = disposition(c, id)
            assert :sys.get_state(c.root_owner).resources[fence] == resource
          after
            stop_supervised(AcquisitionFinalizer)
          end
        end)
      end
    )
  end

  test "missing writer retirement proof cannot free the slot even after terminal projection", %{
    tmp_dir: root
  } do
    {c, bind} = interrupted_prefix(root)
    run_id = IntegrationFixtures.arm(c, bind.id)
    call = "StreamWriter.retire(writer, attempt.fence, 30_000)"

    replacement =
      "#{inspect(__MODULE__)}.lose_retirement_reply(#{call})"

    SourceBarrier.with_source(
      AcquisitionManifest,
      [{"case " <> call <> " do", "case " <> replacement <> " do"}],
      fn ->
        assert {:unproved, {:error, {:unknown, :retirement_unavailable}}} =
                 IntegrationFixtures.run_owned(fn ->
                   AcquisitionManifest.run(c, bind.id, run_id, now() + 30_000)
                 end)

        root_state = :sys.get_state(c.root_owner)
        assert root_state.jobs[bind.id]
        assert root_state.gates[{bind.id, "audio"}].poisoned
        assert Enum.any?(root_state.resources, fn {_, resource} -> resource.active end)
        assert root_state.scopes == %{}
        assert [[^run_id, "settlement_pending", 0, nil, 0, 0]] = disposition(c, bind.id)
      end
    )
  end

  def lose_retirement_reply(:ok), do: {:error, {:unknown, :retirement_unavailable}}
  def lose_retirement_reply(error), do: error

  # These barriers identify one scan transition and delay the real worker's
  # exit after its real result message. No fabricated scheduler state/events.
  defp scheduler_barriers(id) do
    scan = "    s = s |> verify_clean() |> scan_verified()"
    run = "                 result = AcquisitionManifest.run(s.context, id, token, deadline)"
    result = "                 send(coordinator, {:settlement_result, self(), id, token, result})"
    target = inspect(id)

    [
      {scan,
       """
           next = s |> verify_clean() |> scan_verified()
           if Enum.any?(s.jobs, fn {_, job} -> job.id == #{target} end) and
                Enum.any?(next.jobs, fn {_, job} -> job.id != #{target} end) do
             MedFabric.SourceBarrier.pause(:scheduler_refill, {s.jobs, next.jobs})
           end
           s = next
       """},
      {run,
       "                 if id != #{target}, do: MedFabric.SourceBarrier.pause(:scheduler_next, id)\n" <>
         run},
      {result,
       result <>
         "\n                 if id == #{target}, do: MedFabric.SourceBarrier.pause(:scheduler_result, id)"}
    ]
  end

  defp await_scheduler(pid, condition, attempts \\ 200) do
    state = :sys.get_state(pid)

    cond do
      condition.(state) ->
        state

      attempts == 0 ->
        flunk("scheduler did not reach expected state")

      true ->
        Process.sleep(20)
        await_scheduler(pid, condition, attempts - 1)
    end
  end

  defp projection_error(:unsubmitted), do: {:error, {:not_submitted, :unavailable}}

  defp projection_error(:lost_commit_reply),
    do: {:error, {:projection_unknown, :commit_unknown}}

  defp projected_attempt_state(:open, :unsubmitted), do: "reserved"
  defp projected_attempt_state(:finish, :lost_commit_reply), do: "terminal_recorded"
  defp projected_attempt_state(_, _), do: "open"

  defp assert_terminal_after_retry(c, fence, :finish) do
    assert [["terminal"]] =
             S.rows(c.db, "SELECT attempt_state FROM stream_attempts WHERE fence=$1", [fence])
  end

  defp assert_terminal_after_retry(_, _, :open), do: :ok

  defp checked_run(c, id, run_id) do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        result = AcquisitionManifest.run(c, id, run_id, now() + 30_000)
        send(parent, {:manifest_result, self(), result})
      end)

    assert_receive {:manifest_result, ^pid, result}, 10_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert DeviceRootLock.verification_retired?(c.root_owner, id, pid)
    result
  end

  defp disposition(c, id) do
    S.rows(
      c.db,
      "SELECT a.settlement_run_id,a.state,a.verification_attempts,s.frozen_at," <>
        "(SELECT count(*) FROM acquisition_frozen_inputs WHERE acquisition_id=$1)," <>
        "(SELECT count(*) FROM acquisition_manifests WHERE acquisition_id=$1) " <>
        "FROM acquisitions a JOIN acquisition_sessions s USING(id) WHERE a.id=$1",
      [id]
    )
  end

  defp projection_condition(id, operation) do
    operation =
      case operation do
        :open -> "authorization.operation == :open"
        :finish -> "match?({:finish, _}, authorization.operation)"
      end

    "authorization.id == #{inspect(id)} and " <> operation
  end

  defp projection_fault(condition, fault) do
    anchor = "    if authorization.owner == self() do"
    tail = "      {:error, :effect_owner_required}\n    end\n  end"

    case fault do
      :unsubmitted ->
        replacement =
          "    if #{condition} do\n" <>
            "      {:error, {:not_submitted, :unavailable}}\n" <>
            "    else\n" <> anchor

        [
          {anchor, replacement},
          {tail, String.replace_suffix(tail, "\n  end", "\n    end\n  end")}
        ]

      :lost_commit_reply ->
        replacement_tail =
          String.replace_suffix(
            tail,
            "\n  end",
            "\n    if #{condition} and match?({:ok, _}, result), " <>
              "do: {:error, :commit_unknown}, else: result\n  end"
          )

        [{anchor, "    result =\n" <> anchor}, {tail, replacement_tail}]
    end
  end

  defp interrupted_prefix(root, opts \\ []) do
    c = IntegrationFixtures.context(root, opts)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    interrupt_prefix(c, bind, spec)
    {c, bind}
  end

  defp interrupt_prefix(c, bind, spec) do
    {:ok, ingress, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(ingress, {:frame, IntegrationFixtures.frame()})
    {:ok, _} = AcquisitionIngress.call(ingress, :checkpoint)
    {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
  end

  defp reserve(c, id),
    do:
      S.settlement(Context.effects(c), id, fn tx, s ->
        S.reserve_settlement_attempt(tx, s, "audio")
      end)

  defp accounting(c, id),
    do:
      S.rows(
        c.db,
        "SELECT (SELECT count(*) FROM stream_attempts WHERE acquisition_id=a.id),s.generation,a.evidence_bytes,a.verification_attempts FROM acquisitions a JOIN acquisition_sessions s USING(id) WHERE a.id=$1",
        [id]
      )

  defp reservation_barrier do
    call =
      "S.settlement(Context.effects(context), id, fn tx, s ->\n           deadline!(tx, deadline)\n           S.reserve_settlement_attempt(tx, s, name)\n         end)"

    {"case " <> call <> " do",
     "case MedFabric.SourceBarrier.pause(:reservation_committed, " <> call <> ") do"}
  end

  defp job(c, id) do
    parent = self()

    spawn_monitor(fn ->
      receive do
        :run -> :ok
      end

      send(
        parent,
        {:job_result, self(), IntegrationFixtures.run_finalization(c, id, now() + 30_000)}
      )
    end)
  end

  defp playback(owner) do
    parent = self()

    pid =
      spawn(fn ->
        token = make_ref()
        :ok = DeviceRootLock.acquire_playback(owner, token, now() + 1_000)
        send(parent, {:playback, self()})

        receive do
          :release -> send(owner, {:release_playback, self(), token})
        end
      end)

    assert_receive {:playback, ^pid}
    {pid, Process.monitor(pid)}
  end

  defp release({pid, monitor}) do
    send(pid, :release)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
