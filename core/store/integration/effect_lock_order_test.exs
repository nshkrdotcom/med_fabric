Code.require_file("support/fixture.exs", __DIR__)

defmodule MedFabric.Store.EffectLockOrderTest do
  use ExUnit.Case, async: true
  alias MedEx.{Receipt, Serialization}
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.{DeviceSessions, Postgres}
  alias MedFabric.Store.IntegrationFixture, as: F

  setup do
    fixture = F.database()
    :ok = F.encounter(fixture.db)
    principal = F.device(fixture.db)
    hello = F.hello()
    assert {:ok, bind} = S.admit(fixture.db, principal, hello)

    assert {:ok, {attempt, spec, []}} =
             S.reserve_stream(
               fixture.db,
               bind,
               "audio",
               hello["descriptors"]["audio"]["descriptor_ref"]
             )

    receipt = %Receipt{
      stream_id: "audio",
      source_epoch: spec.source_epoch,
      descriptor_ref: spec.descriptor_ref,
      fence: attempt.fence,
      journal_id: "effect-lock-order",
      journal_generation: 1,
      journal_digest: Serialization.sha256("identity"),
      durable_sequence: 0,
      durable_sample: 0
    }

    Map.merge(fixture, %{bind: bind, attempt: attempt, receipt: receipt, principal: principal})
  end

  test "direct receipt projection takes acquisition before attempt against real settlement", c do
    parent = self()

    settlement =
      Task.async(fn ->
        S.settlement(c.db, c.bind.id, fn tx, _ ->
          send(parent, {:settlement_locked, Postgres.backend_id(tx)})

          receive do
            :lock_attempt ->
              # NOWAIT fails immediately if projection took this lock first.
              assert [[fence]] =
                       S.rows(
                         tx,
                         "SELECT fence FROM stream_attempts WHERE fence=$1 FOR UPDATE NOWAIT",
                         [c.attempt.fence]
                       )

              assert fence == c.attempt.fence
              send(parent, :settlement_has_attempt)
          after
            5_000 -> flunk("projection did not reach the acquisition lock")
          end

          receive do
            :release -> :settled
          after
            5_000 -> flunk("settlement barrier was not released")
          end
        end)
      end)

    assert_receive {:settlement_locked, holder}, 3_000

    projection =
      Task.async(fn ->
        Postgrex.transaction(Postgres.pool(c.db), fn tx ->
          send(parent, {:projection_started, Postgres.backend_id(tx)})
          S.record_receipt(tx, c.attempt.fence, c.receipt)
        end)
      end)

    try do
      assert_receive {:projection_started, waiter}, 3_000
      assert F.blocked_by?(c.db, holder)

      assert [[true]] =
               S.rows(c.db, "SELECT $1::int=ANY(pg_blocking_pids($2::int))", [holder, waiter])

      send(settlement.pid, :lock_attempt)
      assert_receive :settlement_has_attempt, 1_000
      send(settlement.pid, :release)
      assert {:ok, :settled} = Task.await(settlement, 3_000)
      assert {:ok, receipt} = Task.await(projection, 3_000)
      assert receipt == c.receipt
    after
      send(settlement.pid, :lock_attempt)
      send(settlement.pid, :release)
      for task <- [settlement, projection], Process.alive?(task.pid), do: Task.shutdown(task)
    end
  end

  test "authorization releases SQL locks before physical work and historical projection", c do
    parent = self()

    effect =
      Task.async(fn ->
        cutoff = System.monotonic_time(:millisecond) + 2_000

        assert {:ok, authorization} =
                 S.authorize_effect(c.db, c.bind, c.attempt.fence, :open, nil, cutoff)

        assert :ok = Postgres.effect_probe(c.db, authorization.admit_by)
        send(parent, :storage_admitted)

        receive do
          :physical_barrier_complete ->
            S.project_effect(c.db, authorization, c.receipt)
        after
          5_000 -> flunk("physical barrier was not released")
        end
      end)

    try do
      assert_receive :storage_admitted, 3_000
      # These actual mutations must complete while the independent disk barrier
      # is still closed. A shared authority transaction held over I/O fails here.
      assert {:ok, %{remaining_ms: remaining}} = S.heartbeat(c.db, c.bind, "while_disk_paused")
      assert remaining > 0

      assert {:ok, :ok} =
               DeviceSessions.revoke(c.db, "encounter", "gateway", "paired_exam", "clinician")

      assert {:error, _} =
               S.authorize_effect(
                 c.db,
                 c.bind,
                 c.attempt.fence,
                 :open,
                 nil,
                 System.monotonic_time(:millisecond) + 2_000
               )

      send(effect.pid, :physical_barrier_complete)
      # Revocation after admission suppresses replies; it does not erase durable
      # evidence that the allowed settlement path can still project.
      assert {:ok, receipt} = Task.await(effect, 3_000)
      assert receipt == c.receipt

      assert [[stored]] =
               S.rows(
                 c.db,
                 "SELECT receipt FROM stream_attempts WHERE fence=$1",
                 [c.attempt.fence]
               )

      assert stored == Receipt.to_map(c.receipt)
    after
      send(effect.pid, :physical_barrier_complete)
      if Process.alive?(effect.pid), do: Task.shutdown(effect)
    end
  end

  test "known backend loss and expired original cutoff forbid submission", c do
    assert {:error, :admission_expired} =
             Postgres.effect_probe(c.db, System.monotonic_time(:millisecond))

    assert {:error, :admission_expired} =
             S.authorize_effect(
               c.db,
               c.bind,
               c.attempt.fence,
               :open,
               nil,
               System.monotonic_time(:millisecond) - 1
             )

    assert [[nil, "reserved"]] =
             S.rows(
               c.db,
               "SELECT receipt,attempt_state FROM stream_attempts WHERE fence=$1",
               [c.attempt.fence]
             )

    {:ok, backend} =
      Postgres.start_link(
        url: System.fetch_env!("DATABASE_URL"),
        parameters: [search_path: c.schema],
        pool_size: 1
      )

    backend = Postgres.bootstrap(backend, c.schema)
    assert :ok = Postgres.effect_probe(backend, System.monotonic_time(:millisecond) + 2_000)
    :ok = GenServer.stop(Postgres.pool(backend))

    assert {:error, :backend_unavailable} =
             Postgres.effect_probe(backend, System.monotonic_time(:millisecond) + 2_000)
  end

  test "an unresponsive server cannot leave a registered startup pool" do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    {:ok, {_, port}} = :inet.sockname(listener)
    name = __MODULE__.UnreadyPool

    try do
      assert {:error, %DBConnection.ConnectionError{}} =
               Postgres.start_link(
                 url: "postgresql://synthetic@127.0.0.1:#{port}/synthetic",
                 name: name,
                 ready_timeout: 100
               )

      assert Process.whereis(name) == nil
    after
      :gen_tcp.close(listener)
    end
  end

  test "a delayed physical result cannot mutate the frozen finalization input", c do
    cutoff = System.monotonic_time(:millisecond) + 2_000

    assert {:ok, authorization} =
             S.authorize_effect(c.db, c.bind, c.attempt.fence, :open, nil, cutoff)

    assert :ok = Postgres.effect_probe(c.db, authorization.admit_by)

    assert {:ok, %{phase: "settlement_pending"}} =
             S.stop(c.db, "encounter", c.bind.id, "clinician")

    assert {:ok, frozen} = S.settlement(c.db, c.bind.id, fn tx, s -> S.freeze(tx, s) end)

    frozen_query =
      "SELECT freeze_id,digest,bytes FROM acquisition_frozen_inputs WHERE acquisition_id=$1"

    before = S.rows(c.db, frozen_query, [c.bind.id])

    assert {:error, :frozen_evidence} = S.project_effect(c.db, authorization, c.receipt)

    assert [[nil, "reserved"]] =
             S.rows(
               c.db,
               "SELECT receipt,attempt_state FROM stream_attempts WHERE fence=$1",
               [c.attempt.fence]
             )

    assert before == S.rows(c.db, frozen_query, [c.bind.id])

    assert [[freeze_id, digest, _]] = before
    assert freeze_id == frozen.freeze_id and digest == frozen.digest
  end
end
