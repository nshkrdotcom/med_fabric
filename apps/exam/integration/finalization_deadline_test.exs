Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.FinalizationDeadlineTest do
  # Uses fixed host names and hot-reloads source with SourceBarrier.
  use ExUnit.Case, async: false
  alias MedEx.Storage.RootAuthority
  alias MedEx.Wire.FrameV1

  alias MedFabric.Exam.{
    AcquisitionFinalizer,
    AcquisitionIngress,
    AcquisitionManifest,
    Context,
    IntegrationFixtures
  }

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
             IntegrationFixtures.run_finalization(c, id, expired)

    IntegrationFixtures.make_due(c, id)
    run_id = IntegrationFixtures.arm(c, id)
    assert {:error, :verification_deadline} = S.begin_verification(c.db, id, run_id, expired)

    assert [["finalizing", 0]] =
             S.rows(c.db, "SELECT state,verification_attempts FROM acquisitions WHERE id=$1", [id])

    assert :sys.get_state(c.root_owner).jobs == %{}
  end

  test "expiry at the locked begin-verification gate cannot charge an attempt", %{tmp_dir: root} do
    {c, id, _} = frozen(root)
    run_id = IntegrationFixtures.arm(c, id)

    anchor =
      "      verification_deadline!(tx, deadline)\n\n      [[freeze_id, digest, bytes, attempts]] ="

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

            send(parent, {:attempt, self(), S.begin_verification(c.db, id, run_id, deadline)})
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
        do: IntegrationFixtures.freeze_fixture(c, bind.id)

      run_id = IntegrationFixtures.arm(c, bind.id)

      {worker, ref} =
        spawn_monitor(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn -> send(worker, :stop) end)

      job = %{
        id: bind.id,
        token: run_id,
        pid: worker,
        result: nil,
        down: false,
        retire_by: now() + 30_000
      }

      state = %{context: c, jobs: %{ref => job}, limit: 1, verified_clean: true}

      result =
        {:settlement_result, worker, bind.id, run_id,
         {:not_started, {:error, :verification_deadline}}}

      {first, second} =
        if unquote(order) == :worker_first, do: {result, :scan}, else: {:scan, result}

      assert {:noreply, state} = AcquisitionFinalizer.handle_info(first, state)
      assert {:noreply, state} = AcquisitionFinalizer.handle_info(second, state)
      assert map_size(state.jobs) == 1

      assert [[^run_id]] =
               S.rows(c.db, "SELECT settlement_run_id FROM acquisitions WHERE id=$1", [bind.id])

      send(worker, :stop)
      assert_receive {:DOWN, ^ref, :process, ^worker, :normal}

      assert {:noreply, state} =
               AcquisitionFinalizer.handle_info({:DOWN, ref, :process, worker, :normal}, state)

      assert {:noreply, state} = AcquisitionFinalizer.handle_info(:scan, state)
      assert state.jobs == %{}
      phase = if unquote(freeze?), do: "finalizing", else: "settlement_pending"
      assert {:ok, ^phase} = S.phase(c.db, bind.id)

      assert [[nil, 0, "capacity", 0]] =
               S.rows(
                 c.db,
                 "SELECT settlement_run_id,verification_attempts,settlement_failure_class,(SELECT count(*) FROM acquisition_manifests WHERE acquisition_id=$1) FROM acquisitions WHERE id=$1",
                 [bind.id]
               )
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
    IntegrationFixtures.mutate(
      c.db,
      "CREATE FUNCTION delay_manifest_insert() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_advisory_xact_lock(63060501); RETURN NEW; END $$",
      []
    )

    IntegrationFixtures.mutate(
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

    assert {:error, :unconfirmed_settlement_result} =
             S.finish_settlement_work(
               c.effect_db,
               id,
               proof.run_id,
               {:ok, String.duplicate("0", 64)}
             )

    assert {:error, :unconfirmed_settlement_result} =
             S.finish_settlement_work(
               c.effect_db,
               id,
               proof.run_id,
               {:error, :verification_deadline}
             )

    assert {:ok, :ok} = S.finish_settlement_work(c.effect_db, id, proof.run_id, {:ok, digest})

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
    run_id = IntegrationFixtures.arm(c, id)
    {dead, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead, :normal}

    job = %{
      id: id,
      token: run_id,
      pid: dead,
      result: {:not_started, {:error, :verification_deadline}},
      down: true,
      retire_by: now() + 30_000
    }

    state = %{context: c, jobs: %{ref => job}, limit: 1, verified_clean: true}

    IntegrationFixtures.with_held_connections([{c.effect_db, 8}], fn ->
      assert {:noreply, next} = AcquisitionFinalizer.handle_info(:scan, state)
      assert next.jobs[ref] == Map.put(job, :retired, true)
      state = next

      assert {:noreply, ^state} =
               AcquisitionFinalizer.handle_info(
                 {:settlement_result, dead, id, S.nonce(), {:ok, "stale"}},
                 state
               )

      assert {:noreply, ^state} =
               AcquisitionFinalizer.handle_info(
                 {:DOWN, make_ref(), :process, dead, :normal},
                 state
               )
    end)

    assert {:noreply, retired} = AcquisitionFinalizer.handle_info(:scan, state)
    assert retired.jobs == %{}
  end

  test "a failed due poll cannot resurrect a successfully retired job", %{tmp_dir: root} do
    {c, id, _} = frozen(root)
    token = IntegrationFixtures.arm(c, id)
    {dead, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead, :normal}

    job = %{
      id: id,
      token: token,
      pid: dead,
      result: {:not_started, {:error, :verification_deadline}},
      down: true,
      retire_by: now() + 30_000
    }

    state = %{context: c, jobs: %{ref => job}, limit: 1, verified_clean: true}

    anchor =
      "  def recovery_ids(db, excluded \\\\ []) when is_list(excluded) and length(excluded) <= 64 do\n"

    SourceBarrier.with_source(
      S,
      [{anchor, anchor <> "    MedFabric.Exam.FinalizationDeadlineTest.fail_due_poll!()\n"}],
      fn ->
        assert {:noreply, retired} = AcquisitionFinalizer.handle_info(:scan, state)
        assert retired.jobs == %{}

        readback = fn ->
          S.rows(
            c.db,
            "SELECT settlement_run_id,settlement_failure_class,verification_attempts,settlement_next_due_at FROM acquisitions WHERE id=$1",
            [id]
          )
        end

        assert [[nil, "capacity", 0, %DateTime{}]] = postimage = readback.()
        assert {:noreply, ^retired} = AcquisitionFinalizer.handle_info(:scan, retired)
        assert readback.() == postimage
      end
    )
  end

  # Fault injection is confined to this test's separately identified module.
  def fail_due_poll!, do: raise(DBConnection.ConnectionError, message: "test due-poll refusal")

  test "arm confirmation and retirement cannot clear another token", %{tmp_dir: root} do
    {c, id, _} = frozen(root)
    token = IntegrationFixtures.arm(c, id)
    wrong = S.nonce()
    assert {:ok, ^token} = S.confirm_settlement_work(c.effect_db, id, token)
    assert {:error, :settlement_run_changed} = S.confirm_settlement_work(c.effect_db, id, wrong)

    assert {:error, :settlement_run_changed} =
             S.finish_settlement_work(c.effect_db, id, wrong, {:error, :verification_deadline})

    assert {:error, :unconfirmed_settlement_result} =
             S.finish_settlement_work(
               c.effect_db,
               id,
               token,
               {:error, {:rollback, :constraint, "23514"}}
             )

    assert {:error, :unconfirmed_settlement_result} =
             S.finish_settlement_work(c.effect_db, id, token, {:error, :commit_unknown})

    assert [[^token, "work_started", 0]] =
             S.rows(
               c.db,
               "SELECT settlement_run_id,settlement_failure_class,verification_attempts FROM acquisitions WHERE id=$1",
               [id]
             )

    assert {:ok, :ok} =
             S.finish_settlement_work(c.effect_db, id, token, {:error, :verification_deadline})

    assert {:error, :settlement_run_changed} = S.confirm_settlement_work(c.effect_db, id, token)
  end

  test "full retired backlog retries one exact record per scan in rotating order", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _} = IntegrationFixtures.device(c, "plx_spot_check")
    assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")

    ids = for n <- 1..64, do: "test-retired-" <> String.pad_leading(Integer.to_string(n), 3, "0")

    jobs =
      Map.new(ids, fn id ->
        {make_ref(),
         %{
           id: id,
           token: S.nonce(),
           pid: nil,
           down: true,
           retired: true,
           reconciling: true,
           result: {:not_started, {:error, :verification_deadline}}
         }}
      end)

    state = %{context: c, jobs: jobs, limit: 1, verified_clean: true}
    anchor = "  def reconcile_settlement_work(db, id, run_id, result) do"

    refusal = """
      def reconcile_settlement_work(_db, "test-retired-" <> _ = id, _run_id, _result) do
        send(self(), {:retired_retry, id})
        {:error, :commit_unknown}
      end
    """

    SourceBarrier.with_source(Settlement, [{anchor, refusal <> anchor}], fn ->
      Enum.reduce(ids ++ [hd(ids)], state, fn id, prior ->
        assert {:noreply, next} = AcquisitionFinalizer.handle_info(:scan, prior)
        assert_receive {:retired_retry, ^id}
        refute_receive {:retired_retry, _}, 0
        assert next.jobs == jobs
        next
      end)
    end)

    # No unresolved record was evicted and the next healthy acquisition was
    # not armed past the fixed capacity boundary.
    assert [[nil, 0]] =
             S.rows(
               c.db,
               "SELECT settlement_run_id,settlement_failures FROM acquisitions WHERE id=$1",
               [bind.id]
             )
  end

  test "an unresolved finish readback frees the physical slot for a different ID in the same scan",
       %{
         tmp_dir: root
       } do
    {c, expired_id, _} = frozen(root)
    run_id = IntegrationFixtures.arm(c, expired_id)
    {next, _hello} = IntegrationFixtures.device(c, "plx_spot_check")
    {:ok, _} = S.stop(c.db, "encounter", next.id, "clinician")
    {dead, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead, :normal}

    expired = %{
      id: expired_id,
      token: run_id,
      pid: dead,
      result: {:not_started, {:error, :verification_deadline}},
      down: true,
      retire_by: now() + 30_000
    }

    state = %{context: c, jobs: %{ref => expired}, limit: 1, verified_clean: true}

    anchor =
      "    with :ok <- before_deadline(deadline),\n         :ok <- confirm_armed_run(context, id, run_id),"

    SourceBarrier.with_source(
      AcquisitionManifest,
      [{anchor, "    MedFabric.SourceBarrier.pause(:refill_started, id)\n" <> anchor}],
      fn ->
        SourceBarrier.arm(:refill_started, :any)
        readback = finish_readback_anchor()
        force_lost_reply = "      {:ok, :ok} -> {:error, :commit_unknown}"

        {state, worker, barrier} =
          SourceBarrier.with_source(
            Settlement,
            [{readback, force_lost_reply <> "\n" <> readback}],
            fn ->
              assert {:noreply, state} = AcquisitionFinalizer.handle_info(:scan, state)
              next_id = next.id
              assert_receive {:fabric_barrier, worker, :refill_started, barrier, ^next_id}, 2_000
              {state, worker, barrier}
            end
          )

        assert map_size(state.jobs) == 2
        assert state.jobs[ref].retired and state.jobs[ref].reconciling
        next_id = next.id
        [{new_ref, new_job}] = Map.to_list(Map.delete(state.jobs, ref))
        assert new_job.pid == worker

        assert {:noreply, ^state} =
                 AcquisitionFinalizer.handle_info(
                   {:settlement_result, dead, expired_id, run_id, {:ok, "stale"}},
                   state
                 )

        assert {:noreply, ^state} =
                 AcquisitionFinalizer.handle_info({:DOWN, ref, :process, dead, :normal}, state)

        send(worker, {:fabric_continue, barrier})
        token = new_job.token

        assert_receive {:settlement_result, ^worker, ^next_id, ^token, {:retired, {:ok, _}}} =
                         result,
                       5_000

        assert_receive {:DOWN, ^new_ref, :process, ^worker, :normal} = down, 2_000
        assert {:noreply, state} = AcquisitionFinalizer.handle_info(result, state)
        assert {:noreply, state} = AcquisitionFinalizer.handle_info(down, state)
        assert {:noreply, state} = AcquisitionFinalizer.handle_info(:scan, state)
        assert state.jobs == %{}
      end
    )
  end

  test "finish readback preserves an authorized successor armed after commit", %{tmp_dir: root} do
    {c, id, frozen} = frozen(root)
    token = IntegrationFixtures.arm(c, id)
    readback = finish_readback_anchor()

    successor_before_readback = """
          {:ok, :ok} ->
            MedFabric.Exam.FinalizationDeadlineTest.arm_successor(db, id)
            confirm_retired(db, id, result)
    """

    SourceBarrier.with_source(
      Settlement,
      [{readback, successor_before_readback <> readback}],
      fn ->
        assert {:error, :commit_unknown} =
                 S.finish_settlement_work(c.effect_db, id, token, {:error, :manifest_capacity})

        assert_receive {:successor, successor}
        refute successor == token

        assert [[^successor, "work_started", 1, 1, true]] =
                 S.rows(
                   c.db,
                   "SELECT settlement_run_id,settlement_failure_class,settlement_failures," <>
                     "verification_attempts,settlement_next_due_at IS NOT NULL " <>
                     "FROM acquisitions WHERE id=$1",
                   [id]
                 )

        assert {:ok, :retired_no_claim} =
                 S.reconcile_settlement_work(c.effect_db, id, token, {:error, :manifest_capacity})

        assert [[^successor, "work_started"]] =
                 S.rows(
                   c.db,
                   "SELECT settlement_run_id,settlement_failure_class FROM acquisitions WHERE id=$1",
                   [id]
                 )

        assert [[frozen.freeze_id, frozen.digest]] ==
                 S.rows(
                   c.db,
                   "SELECT freeze_id,digest FROM acquisition_frozen_inputs WHERE acquisition_id=$1",
                   [id]
                 )
      end
    )
  end

  test "delayed finish reconciliation survives DB outage after commit_unknown and frees slot on reconnect",
       %{tmp_dir: root} do
    {c, id, _} = frozen(root)
    run_id = IntegrationFixtures.arm(c, id)
    {dead, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead, :normal}

    job = %{
      id: id,
      token: run_id,
      pid: dead,
      result: {:not_started, {:error, :verification_deadline}},
      down: true,
      reconciling: false,
      retire_by: now() + 30_000
    }

    state = %{context: c, jobs: %{ref => job}, limit: 1, verified_clean: true}
    readback = finish_readback_anchor()
    force_outage = "      {:ok, :ok} -> {:error, :commit_unknown}"

    state =
      SourceBarrier.with_source(
        Settlement,
        [{readback, force_outage <> "\n" <> readback}],
        fn ->
          assert {:noreply, next} = AcquisitionFinalizer.handle_info(:scan, state)
          assert next.jobs[ref].reconciling == true
          assert next.jobs[ref].retired == true
          put_in(next.jobs[ref].retire_by, now() - 1)
        end
      )

    IntegrationFixtures.with_held_connections([{c.effect_db, 8}], fn ->
      assert {:noreply, ^state} = AcquisitionFinalizer.handle_info(:scan, state)
    end)

    assert {:noreply, cleared} = AcquisitionFinalizer.handle_info(:scan, state)
    assert cleared.jobs == %{}

    assert [[nil, "capacity", 0]] =
             S.rows(
               c.db,
               "SELECT settlement_run_id,settlement_failure_class,verification_attempts FROM acquisitions WHERE id=$1",
               [id]
             )
  end

  test "checked retirement unwinds acquired gates on transient read failure without blocking integrity",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, hello} = IntegrationFixtures.device(c)
    {:ok, audio} = MedEx.Serialization.stream_spec(hello["descriptors"]["audio"])
    {:ok, ecg} = MedEx.Serialization.stream_spec(hello["descriptors"]["ecg"])

    {:ok, a_in, _} =
      AcquisitionIngress.open(c, bind, "audio", audio.descriptor_ref)

    {:ok, _} = AcquisitionIngress.call(a_in, {:frame, IntegrationFixtures.frame()})
    {:ok, _} = AcquisitionIngress.call(a_in, :checkpoint)
    :ok = AcquisitionIngress.call(a_in, :retire)

    {:ok, e_in, %{receipt: ecg_receipt}} =
      AcquisitionIngress.open(c, bind, "ecg", ecg.descriptor_ref)

    {:ok, _} =
      AcquisitionIngress.call(
        e_in,
        {:frame,
         %FrameV1{
           stream_number: 2,
           source_epoch: 0,
           config_epoch: :unknown,
           sample_count: 2,
           sequence: 0,
           first_sample: 0,
           payload: <<1, 0, 2, 0>>
         }
         |> FrameV1.encode()
         |> elem(1)}
      )

    {:ok, _} = AcquisitionIngress.call(e_in, :checkpoint)
    Process.exit(e_in, :kill)
    assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")

    ecg_chunk =
      Path.join(
        AcquisitionManifest.attempt_dir(c, bind.id, "ecg", ecg_receipt.fence),
        "00000001.mec4"
      )

    File.chmod!(ecg_chunk, 0o000)

    try do
      assert {:error, {:read_failed, :eacces}} = IntegrationFixtures.run_finalization(c, bind.id)
      root_state = :sys.get_state(c.root_owner)
      assert root_state.jobs == %{}
      refute Map.has_key?(root_state.gates, {bind.id, "audio"})
      assert root_state.gates[{bind.id, "ecg"}].poisoned == true

      assert [["settlement_pending", nil, "capacity", 0]] =
               S.rows(
                 c.db,
                 "SELECT state,settlement_run_id,settlement_failure_class,verification_attempts FROM acquisitions WHERE id=$1",
                 [bind.id]
               )
    after
      File.chmod!(ecg_chunk, 0o600)
    end

    :ok = IntegrationFixtures.make_due(c, bind.id)
    assert {:ok, _} = IntegrationFixtures.run_finalization(c, bind.id)
    assert {:ok, "sealed"} = S.phase(c.db, bind.id)
  end

  defp finish_readback_anchor do
    "      {:error, :commit_unknown} -> confirm_retired(db, id, result)\n" <>
      "      outcome -> outcome\n    end\n  end\n\n" <>
      "  @doc \"Reconcile a retired run whose earlier finish transaction had an unknown COMMIT.\""
  end

  def arm_successor(db, id) do
    context = %{db: db, effect_db: db}
    :ok = IntegrationFixtures.make_due(context, id)
    send(self(), {:successor, IntegrationFixtures.arm(context, id)})
  end

  defp frozen(root) do
    c = IntegrationFixtures.context(root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    {:ok, frozen} = IntegrationFixtures.freeze_fixture(c, bind.id)
    {c, bind.id, frozen}
  end

  defp proof(c, id, frozen) do
    deadline = now() + 30_000
    run_id = IntegrationFixtures.arm(c, id)
    {:ok, _} = S.begin_verification(c.db, id, run_id, deadline)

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
      run_id: run_id,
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
