Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.SettlementReservationTest do
  # Uses fixed host names and hot-reloads source with SourceBarrier.
  use ExUnit.Case, async: false

  alias MedFabric.Exam.{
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

  for operation <- [:open, :finish] do
    test "unsubmitted #{operation} projection cannot release the settlement fence", %{
      tmp_dir: root
    } do
      {c, bind} = interrupted_prefix(root)
      run_id = IntegrationFixtures.arm(c, bind.id)

      condition =
        case unquote(operation) do
          :open -> "authorization.operation == :open"
          :finish -> "match?({:finish, _}, authorization.operation)"
        end

      anchor = "    if authorization.owner == self() do"

      replacement =
        "    if #{condition} do\n" <>
          "      {:error, {:not_submitted, :unavailable}}\n" <>
          "    else\n" <> anchor

      # Return the existing typed no-submission result without entering SQL.
      # The writer's actual open/terminal effect has already happened.
      tail = "      {:error, :effect_owner_required}\n    end\n  end"
      replacement_tail = String.replace_suffix(tail, "\n  end", "\n    end\n  end")

      SourceBarrier.with_source(
        MedFabric.Store.AcquisitionSessions.Effects,
        [{anchor, replacement}, {tail, replacement_tail}],
        fn ->
          assert {:unproved, {:error, {:not_submitted, :unavailable}}} =
                   IntegrationFixtures.run_owned(fn ->
                     AcquisitionManifest.run(c, bind.id, run_id, now() + 30_000)
                   end)

          root_state = :sys.get_state(c.root_owner)
          assert root_state.jobs[bind.id]
          assert root_state.gates[{bind.id, "audio"}].poisoned
          assert map_size(root_state.resources) > 0
          assert root_state.scopes == %{}

          [[fence, attempt_state, receipt]] =
            S.rows(
              c.db,
              "SELECT fence,attempt_state,receipt FROM stream_attempts WHERE acquisition_id=$1 " <>
                "ORDER BY generation DESC LIMIT 1",
              [bind.id]
            )

          assert File.regular?(
                   Path.join(
                     AcquisitionManifest.attempt_dir(c, bind.id, "audio", fence),
                     "00000001.mec4"
                   )
                 )

          case unquote(operation) do
            :open ->
              assert attempt_state == "reserved" and is_nil(receipt)

            :finish ->
              assert attempt_state == "open" and is_map(receipt)
          end

          assert [[^run_id, "settlement_pending", 0]] =
                   S.rows(
                     c.db,
                     "SELECT settlement_run_id,state,verification_attempts FROM acquisitions WHERE id=$1",
                     [bind.id]
                   )

          assert [[0]] =
                   S.rows(
                     c.db,
                     "SELECT count(*) FROM acquisition_manifests WHERE acquisition_id=$1",
                     [bind.id]
                   )
        end
      )
    end
  end

  defp interrupted_prefix(root, opts \\ []) do
    c = IntegrationFixtures.context(root, opts)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    {:ok, ingress, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(ingress, {:frame, IntegrationFixtures.frame()})
    {:ok, _} = AcquisitionIngress.call(ingress, :checkpoint)
    {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    {c, bind}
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
