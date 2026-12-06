Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.FinalizationDeadlineTest do
  # Uses fixed host names and hot-reloads source with SourceBarrier.
  use ExUnit.Case, async: false
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Exam.{AcquisitionFinalizer, AcquisitionManifest, Context, IntegrationFixtures}
  alias MedFabric.SourceBarrier
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.AcquisitionSessions.Settlement
  alias MedFabric.Store.Postgres
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "expired admission consumes neither a root slot nor a verification attempt", %{
    tmp_dir: root
  } do
    {c, id, _frozen} = frozen(root)
    expired = now() - 1

    assert {:error, :verification_deadline} =
             MedFabric.Exam.IntegrationFixtures.run_finalization(c, id, expired)

    assert {:error, :verification_deadline} = S.begin_verification(c.db, id, expired)

    assert [["finalizing", 0]] =
             S.rows(c.db, "SELECT state,verification_attempts FROM acquisitions WHERE id=$1", [id])

    assert :sys.get_state(c.root_owner).jobs == %{}
  end

  test "expiry at the locked begin-verification gate cannot charge an attempt", %{tmp_dir: root} do
    {c, id, _} = frozen(root)
    anchor = "      verification_deadline!(tx, deadline)\n\n      case S.rows("

    SourceBarrier.with_source(
      Settlement,
      [{anchor, "      MedFabric.SourceBarrier.pause(:begin_attempt, :before)\n" <> anchor}],
      fn ->
        parent = self()
        deadline = now() + 500

        {worker, monitor} =
          spawn_monitor(fn ->
            receive do
              :run -> :ok
            end

            send(parent, {:attempt, self(), S.begin_verification(c.db, id, deadline)})
          end)

        SourceBarrier.arm(:begin_attempt, worker)
        send(worker, :run)
        assert_receive {:fabric_barrier, ^worker, :begin_attempt, token, :before}, 1_000
        Process.send_after(self(), :attempt_deadline_elapsed, max(0, deadline - now() + 1))
        assert_receive :attempt_deadline_elapsed, 1_000
        send(worker, {:fabric_continue, token})
        assert_receive {:attempt, ^worker, {:error, :verification_deadline}}, 2_000
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000

        assert [[0]] =
                 S.rows(c.db, "SELECT verification_attempts FROM acquisitions WHERE id=$1", [id])
      end
    )
  end

  for order <- [:worker_first, :timer_first], freeze? <- [false, true] do
    test "#{order} expiry has one locked phase policy (frozen=#{freeze?})", %{tmp_dir: root} do
      c = IntegrationFixtures.context(root)
      {bind, _, _, _} = IntegrationFixtures.browser(c)
      assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")

      if unquote(freeze?),
        do: S.settlement(Context.effects(c), bind.id, fn tx, s -> S.freeze(tx, s) end)

      ref = make_ref()
      timer = Process.send_after(self(), :unused_deadline, 30_000)

      worker =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      job = %{
        id: bind.id,
        pid: worker,
        deadline: now() - 1,
        timer: timer,
        retiring: false,
        result: nil,
        down: false,
        phase_confirmed: false,
        needs_reconcile: false
      }

      state = %{context: c, jobs: %{ref => job}, limit: 1}
      result = {:verification_result, worker, bind.id, {:error, :verification_deadline}}
      timeout = {:verification_deadline, ref}

      {first, second} =
        if unquote(order) == :worker_first, do: {result, timeout}, else: {timeout, result}

      assert {:noreply, state} = AcquisitionFinalizer.handle_info(first, state)
      assert {:noreply, state} = AcquisitionFinalizer.handle_info(second, state)
      assert state.jobs[ref].phase_confirmed
      assert map_size(state.jobs) == 1
      phase = if unquote(freeze?), do: "verification_blocked", else: "integrity_blocked"
      assert {:ok, ^phase} = S.phase(c.db, bind.id)

      assert [[0, 0]] =
               S.rows(
                 c.db,
                 "SELECT verification_attempts,(SELECT count(*) FROM acquisition_manifests WHERE acquisition_id=$1) FROM acquisitions WHERE id=$1",
                 [bind.id]
               )

      send(worker, :stop)
    end
  end

  for point <- [:before_digest, :root_proof, :first_mutation] do
    test "expiry at #{point} cannot admit a promotion", %{tmp_dir: root} do
      {c, id, frozen} = frozen(root)
      proof = proof(c, id, frozen)
      point = unquote(point)
      {needle, replacement} = promotion_barrier(point)

      SourceBarrier.with_source(Settlement, [{needle, replacement}], fn ->
        parent = self()
        deadline = now() + 500

        {worker, monitor} =
          spawn_monitor(fn ->
            receive do
              :run -> :ok
            end

            send(parent, {:promoted, self(), S.promote(c.db, id, proof, deadline)})
          end)

        SourceBarrier.arm(point, worker)
        send(worker, :run)
        assert_receive {:fabric_barrier, ^worker, ^point, token, :before}, 1_000

        timer =
          Process.send_after(self(), :original_deadline_elapsed, max(0, deadline - now() + 1))

        assert_receive :original_deadline_elapsed, 1_000
        Process.cancel_timer(timer)
        send(worker, {:fabric_continue, token})
        assert_receive {:promoted, ^worker, {:error, :verification_deadline}}, 3_000
        assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000

        assert [[0]] =
                 S.rows(
                   c.db,
                   "SELECT count(*) FROM acquisition_manifests WHERE acquisition_id=$1",
                   [id]
                 )

        assert {:ok, "finalizing"} = S.phase(c.db, id)
      end)
    end
  end

  test "an admitted transaction can commit after deadline and identical sealed proof is idempotent",
       %{tmp_dir: root} do
    {c, id, frozen} = frozen(root)
    proof = proof(c, id, frozen)
    # A real SQL trigger holds the transaction after promotion's admission test.
    S.rows(
      c.db,
      "CREATE FUNCTION delay_manifest_insert() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_advisory_xact_lock(63060501); RETURN NEW; END $$",
      []
    )

    S.rows(
      c.db,
      "CREATE TRIGGER delay_manifest BEFORE INSERT ON acquisition_manifests FOR EACH ROW EXECUTE FUNCTION delay_manifest_insert()",
      []
    )

    parent = self()

    locker =
      Task.async(fn ->
        Postgres.write(Context.effects(c), fn tx ->
          S.rows(tx, "SELECT pg_advisory_xact_lock(63060501)", [])
          send(parent, :locked)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :locked
    deadline = now() + 500
    worker = Task.async(fn -> S.promote(c.db, id, proof, deadline) end)
    # The advisory-lock wait proves this write was admitted. Observe real PG
    # state instead of inferring admission from elapsed wall-clock time.
    await_advisory_wait(c, deadline)
    timer = Process.send_after(self(), :admitted_deadline_elapsed, max(0, deadline - now() + 1))
    assert_receive :admitted_deadline_elapsed, 1_000
    Process.cancel_timer(timer)
    send(locker.pid, :release)
    assert {:ok, :ok} = Task.await(locker, 2_000)
    assert {:ok, digest} = Task.await(worker, 2_000)
    assert digest == proof.digest

    assert {:ok, ^digest} =
             IntegrationFixtures.run_owned(fn -> S.promote(c.db, id, proof, now() - 1) end)

    assert [[1]] =
             S.rows(c.db, "SELECT count(*) FROM acquisition_manifests WHERE acquisition_id=$1", [
               id
             ])
  end

  test "DB failure retains the retiring job after DOWN and ignores stale worker events", %{
    tmp_dir: root
  } do
    {c, id, _} = frozen(root)
    dead = spawn(fn -> :ok end)
    monitor = Process.monitor(dead)
    assert_receive {:DOWN, ^monitor, :process, ^dead, _}
    c = %{c | db: dead}
    ref = make_ref()
    timer = Process.send_after(self(), :unused, 30_000)

    job = %{
      id: id,
      pid: dead,
      deadline: now() - 1,
      timer: timer,
      retiring: false,
      result: nil,
      down: false,
      phase_confirmed: false,
      needs_reconcile: false
    }

    s = %{context: c, jobs: %{ref => job}, limit: 1}
    assert {:noreply, s} = AcquisitionFinalizer.handle_info({:verification_deadline, ref}, s)
    assert s.jobs[ref].needs_reconcile

    assert {:noreply, s} =
             AcquisitionFinalizer.handle_info({:DOWN, ref, :process, dead, :normal}, s)

    assert s.jobs[ref].down and s.jobs[ref].needs_reconcile

    assert {:noreply, ^s} =
             AcquisitionFinalizer.handle_info(
               {:verification_result, self(), id, {:ok, "stale"}},
               s
             )

    assert {:noreply, ^s} =
             AcquisitionFinalizer.handle_info({:DOWN, make_ref(), :process, dead, :normal}, s)
  end

  test "a reconciled DOWN job at the limit frees a slot for a different ID in the same scan", %{
    tmp_dir: root
  } do
    {c, expired_id, _} = frozen(root)
    {next, _hello} = IntegrationFixtures.device(c, "plx_spot_check")
    {:ok, _} = S.stop(c.db, "encounter", next.id, "clinician")
    {dead, dead_monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^dead_monitor, :process, ^dead, :normal}

    live =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> send(live, :stop) end)
    retired_ref = make_ref()
    live_ref = make_ref()

    expired = %{
      id: expired_id,
      pid: dead,
      deadline: now() - 1,
      timer: nil,
      retiring: true,
      result: {:error, :verification_deadline},
      down: true,
      phase_confirmed: false,
      needs_reconcile: true
    }

    retained = %{
      expired
      | id: "other_retained_job",
        pid: live,
        down: false,
        phase_confirmed: true,
        needs_reconcile: false
    }

    state = %{
      context: c,
      jobs: %{retired_ref => expired, live_ref => retained},
      limit: 2
    }

    anchor =
      "    with :ok <- before_deadline(deadline),\n         :ok <- DeviceRootLock.verification_slot(context.root_owner, id) do"

    SourceBarrier.with_source(
      AcquisitionManifest,
      [{anchor, "    MedFabric.SourceBarrier.pause(:refill_started, id)\n" <> anchor}],
      fn ->
        SourceBarrier.arm(:refill_started, :any)
        assert {:noreply, state} = AcquisitionFinalizer.handle_info(:scan, state)
        assert map_size(state.jobs) == 2
        refute Map.has_key?(state.jobs, retired_ref)
        assert state.jobs[live_ref].pid == live
        next_id = next.id
        assert_receive {:fabric_barrier, new_worker, :refill_started, token, ^next_id}, 1_000

        assert {:noreply, ^state} =
                 AcquisitionFinalizer.handle_info({:verification_deadline, retired_ref}, state)

        assert {:noreply, ^state} =
                 AcquisitionFinalizer.handle_info(
                   {:verification_result, dead, expired_id, {:ok, "stale"}},
                   state
                 )

        assert {:noreply, ^state} =
                 AcquisitionFinalizer.handle_info(
                   {:DOWN, retired_ref, :process, dead, :normal},
                   state
                 )

        # No production hook or mocked retirement result: the dead worker has no
        # root job, consumer, permit, gate or resource, and the locked phase write
        # was acknowledged before the actual scan could admit this worker.
        send(new_worker, {:fabric_continue, token})
        assert_receive {:verification_result, ^new_worker, ^next_id, {:ok, _}}, 5_000
        assert_receive {:DOWN, new_ref, :process, ^new_worker, :normal}, 1_000
        Process.cancel_timer(state.jobs[new_ref].timer)
      end
    )
  end

  defp frozen(root) do
    c = IntegrationFixtures.context(root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    {:ok, frozen} = S.settlement(Context.effects(c), bind.id, fn tx, s -> S.freeze(tx, s) end)
    {c, bind.id, frozen}
  end

  defp proof(c, id, frozen) do
    deadline = now() + 30_000
    {:ok, _} = S.begin_verification(c.db, id, deadline)

    {:ok, verified} =
      IntegrationFixtures.run_owned(fn ->
        AcquisitionManifest.verify_inputs(c, frozen, :read, deadline)
      end)

    {:ok, built} = AcquisitionManifest.build(verified)

    {:ok, root} =
      IntegrationFixtures.run_owned(fn ->
        RootAuthority.request(c.root_owner, c.artifact_dir)
      end)

    %{
      root_owner: c.root_owner,
      root: root.root,
      root_token: root.token,
      freeze_id: frozen.freeze_id,
      frozen_digest: frozen.digest,
      outputs: verified.outputs,
      expected_receipts: verified.expected_receipts,
      digest: built.digest,
      manifest: built.manifest
    }
  end

  defp await_advisory_wait(c, deadline) do
    rows =
      S.rows(
        Context.reads(c),
        "SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND wait_event='advisory' AND pid<>pg_backend_pid()",
        []
      )

    cond do
      rows != [[0]] ->
        :ok

      now() >= deadline ->
        flunk("promotion never reached its post-admission SQL barrier")

      true ->
        receive do
        after
          5 -> :ok
        end

        await_advisory_wait(c, deadline)
    end
  end

  defp promotion_barrier(:before_digest) do
    needle = "with :ok <- validate_promotion_digests(proof) do"

    {needle,
     "with :ok <- MedFabric.SourceBarrier.before(:before_digest, fn -> validate_promotion_digests(proof) end) do"}
  end

  defp promotion_barrier(:root_proof) do
    needle = "    unless RootAuthority.check(proof.root_owner, proof.root,"
    {needle, "    MedFabric.SourceBarrier.pause(:root_proof, :before)\n" <> needle}
  end

  defp promotion_barrier(:first_mutation) do
    needle =
      "    verification_deadline!(tx, deadline)\n    Enum.each(proof.outputs, &promote_output!(tx, proof.manifest, &1))"

    {needle, "    MedFabric.SourceBarrier.pause(:first_mutation, :before)\n" <> needle}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
