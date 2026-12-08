Code.require_file("support/fixture.exs", __DIR__)

defmodule MedFabric.Store.PostgresTest do
  # Each fixture owns its schema, deployment UUID and unnamed database pool.
  use ExUnit.Case, async: true
  alias MedFabric.Domain.{Evidence, Review}
  alias MedFabric.Store.{AcquisitionSessions, Encounters, Postgres, Records, Recovery}
  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.IntegrationFixture, as: F

  setup do
    fixture = F.database()
    F.encounter(fixture.db)
    source = F.manual(fixture.db)

    {:ok, plan} =
      Review.plan(
        source,
        "clinician",
        "accept_request",
        %{"decision" => "accept"},
        ~U[2026-11-24 12:00:01Z]
      )

    Map.merge(fixture, %{source: source, plan: plan})
  end

  test "pinned driver reports SQLSTATE, explicit rollback and pre-entry policy refusal", c do
    pool = Postgres.pool(c.db)

    assert {:ok, :ok} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(tx, "CREATE TABLE driver_probe (id integer PRIMARY KEY)", [])
               :ok
             end)

    assert {:error, {:rollback, :constraint, "23505"}} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(tx, "INSERT INTO driver_probe VALUES (1),(1)", [])
             end)

    assert {:ok, [[0]]} =
             Postgres.read(c.db, fn tx ->
               Postgrex.query!(tx, "SELECT count(*) FROM driver_probe", []).rows
             end)

    # The actual driver supplies the wire SQLSTATE string under :pg_code.
    assert {:error, %Postgrex.Error{postgres: %{pg_code: "23505", code: :unique_violation}}} =
             Postgrex.query(pool, "INSERT INTO driver_probe VALUES (1),(1)", [])

    invalid = %{c.db | durability_policy: %{commit: :local_durable, schema: "wrong"}}

    assert {:error, :durability_policy_violation} =
             Postgres.write(invalid, fn _ ->
               flunk("unsafe session entered application callback")
             end)

    assert {:ok, [[1]]} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(tx, "INSERT INTO driver_probe VALUES (1) RETURNING id", []).rows
             end)
  end

  test "an expired callback cannot return its write for commit", c do
    assert {:ok, _} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(
                 tx,
                 "CREATE TABLE late_callback_probe (id integer PRIMARY KEY)",
                 []
               )
             end)

    assert {:error, _} =
             Postgres.write(
               c.db,
               fn tx ->
                 Postgrex.query!(tx, "INSERT INTO late_callback_probe VALUES (1)", [])
                 Process.sleep(250)
                 :ok
               end,
               timeout: 200
             )

    assert {:ok, [[0]]} =
             Postgres.read(c.db, fn tx ->
               Postgrex.query!(tx, "SELECT count(*) FROM late_callback_probe", []).rows
             end)
  end

  test "startup checks every physical connection and preserves remote_apply", c do
    # One isolated pool configured with the stronger mode. Checkout all slots
    # at once and observe distinct backend identities and effective settings.
    pool =
      start_supervised!(
        {Postgres,
         url: System.fetch_env!("DATABASE_URL"),
         pool_size: 2,
         parameters: [search_path: c.schema, synchronous_commit: "remote_apply"]}
      )

    db = %{c.db | pool: pool}
    parent = self()

    holders =
      for _ <- 1..2 do
        Task.async(fn ->
          Postgres.write(
            db,
            fn tx ->
              [[pid, mode]] =
                Postgrex.query!(
                  tx,
                  "SELECT pg_backend_pid(), current_setting('synchronous_commit')",
                  []
                ).rows

              send(parent, {:driver_ready, self(), pid, mode})

              receive do
                :release -> :ok
              after
                5_000 -> flunk("checkout not released")
              end
            end,
            timeout: 10_000
          )
        end)
      end

    assert_receive {:driver_ready, first, pid1, "remote_apply"}, 1_000
    assert_receive {:driver_ready, second, pid2, "remote_apply"}, 1_000
    refute pid1 == pid2

    assert {:error, {:not_submitted, :unavailable}} =
             Postgres.write(db, fn _ -> flunk("saturated pool entered callback") end)

    assert {:error, {:not_submitted, :checkout_refused}} =
             Postgres.write(db, fn _ -> flunk("admission entered without checkout") end,
               admission: true
             )

    send(first, :release)
    send(second, :release)
    assert Enum.map(holders, &Task.await(&1, 2_000)) == [{:ok, :ok}, {:ok, :ok}]
  end

  test "lost backend cannot turn an explicit rollback reason into an acknowledged rejection", c do
    pool =
      start_supervised!(
        {Postgres,
         url: System.fetch_env!("DATABASE_URL"), pool_size: 1, parameters: [search_path: c.schema]}
      )

    db = %{c.db | pool: pool}
    parent = self()

    assert {:ok, _} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(
                 tx,
                 "CREATE TABLE rollback_receipt_probe (id integer PRIMARY KEY)",
                 []
               )
             end)

    assert {:error, {:rejected, :explicit_refusal}} =
             Postgres.write(db, fn tx ->
               Postgrex.rollback(tx, {:domain_rejected, :explicit_refusal})
             end)

    worker =
      Task.async(fn ->
        Postgres.write(
          db,
          fn tx ->
            Postgrex.query!(tx, "INSERT INTO rollback_receipt_probe VALUES (1)", [])
            send(parent, {:rollback_ready, Postgres.backend_id(tx)})

            receive do
              :rollback -> Postgrex.rollback(tx, {:domain_rejected, :explicit_refusal})
            after
              5_000 -> flunk("rollback barrier not released")
            end
          end,
          timeout: 10_000
        )
      end)

    try do
      assert_receive {:rollback_ready, backend}, 3_000

      assert [[true]] =
               Postgrex.query!(Postgres.pool(c.db), "SELECT pg_terminate_backend($1, 5000)", [
                 backend
               ]).rows

      send(worker.pid, :rollback)
      assert {:error, :commit_unknown} = Task.await(worker, 5_000)
      assert [[0]] = S.rows(c.db, "SELECT count(*) FROM rollback_receipt_probe", [])
    after
      Task.shutdown(worker, :brutal_kill)
    end
  end

  test "lost native ROLLBACK reply cannot acknowledge a domain rejection", c do
    assert {:ok, _} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(
                 tx,
                 "CREATE TABLE rollback_drop_probe (id integer PRIMARY KEY)",
                 []
               )
             end)

    {db, flag} = commit_drop_proxy(c, 1)

    assert {:error, :commit_unknown} =
             Postgres.write(db, fn tx ->
               Postgrex.query!(tx, "INSERT INTO rollback_drop_probe VALUES (1)", [])
               :atomics.put(flag, 1, 8)
               Postgrex.rollback(tx, {:domain_rejected, :explicit_refusal})
             end)

    assert_receive :proxy_dropped_rollback_reply, 3_000
    assert [[0]] = S.rows(c.db, "SELECT count(*) FROM rollback_drop_probe", [])
    assert {:ok, [[_, _, _, _]]} = await_reconnect(db, 40)
  end

  test "backend termination after application DML is unknown and reconnect is durable", c do
    pool =
      start_supervised!(
        {Postgres,
         url: System.fetch_env!("DATABASE_URL"),
         pool_size: 1,
         parameters: [search_path: c.schema, synchronous_commit: "remote_apply"]}
      )

    db = %{c.db | pool: pool}
    parent = self()

    assert {:ok, :ok} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(tx, "CREATE TABLE shutdown_probe (id integer PRIMARY KEY)", [])
               :ok
             end)

    worker =
      Task.async(fn ->
        Postgres.write(
          db,
          fn tx ->
            Postgrex.query!(tx, "INSERT INTO shutdown_probe VALUES (1)", [])
            send(parent, {:submitted, Postgres.backend_id(tx)})

            receive do
              :continue -> Postgrex.query!(tx, "SELECT 1", [])
            after
              5_000 -> flunk("backend termination barrier not released")
            end
          end,
          timeout: 10_000
        )
      end)

    try do
      assert_receive {:submitted, backend}, 3_000
      # Independent real connection kills the backend after DML was accepted.
      assert [[true]] =
               Postgrex.query!(Postgres.pool(c.db), "SELECT pg_terminate_backend($1, 5000)", [
                 backend
               ]).rows

      send(worker.pid, :continue)
      assert {:error, :commit_unknown} = Task.await(worker, 5_000)

      assert {:ok, [[0]]} =
               Postgres.read(c.db, fn tx ->
                 Postgrex.query!(tx, "SELECT count(*) FROM shutdown_probe", []).rows
               end)

      # Exercise the physical replacement connection and its after_connect
      # policy, not just a different connection already in a pool.
      assert {:ok, [[replacement, "remote_apply", "on", "on"]]} =
               await_reconnect(db, 100)

      refute replacement == backend
    after
      send(worker.pid, :continue)
      if Process.alive?(worker.pid), do: Task.shutdown(worker)
    end
  end

  test "concurrent retries commit exactly one native decision, observation and unprepared intent",
       c do
    tasks = for _ <- 1..4, do: Task.async(fn -> Records.accept_plan(c.db, c.plan) end)
    results = Enum.map(tasks, &Task.await(&1, 10_000))
    assert [{:ok, outcome}] = Enum.uniq(results)
    assert [observation] = outcome.observations

    assert [[1, 1, 1]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT (SELECT count(*) FROM reviews),(SELECT count(*) FROM observations),(SELECT count(*) FROM outbox_deliveries)",
               []
             )

    assert [["pending", nil, nil, "urn:uuid:" <> namespace, ^observation]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT status,destination,resource,identifier_system,identifier_value FROM outbox_deliveries WHERE id=$1",
               [observation]
             )

    assert namespace == c.uuid
    assert {:error, :destination_missing} = Encounters.export(c.db, "encounter")
    assert {:ok, entries} = Records.list(c.db, "encounter", "clinician")
    assert [%{decision: decision, observation: ^observation, status: "pending"}] = entries
    assert decision == outcome.decision_id
  end

  test "rollback removes the whole clinical transaction while preserving entered manual evidence",
       c do
    assert {:error, :rollback_check} =
             Postgrex.transaction(Postgres.pool(c.db), fn tx ->
               assert {:ok, %{observations: [_]}} = Records.accept_plan(tx, c.plan)
               Postgrex.rollback(tx, :rollback_check)
             end)

    assert [[0, 0, 0, 1]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT (SELECT count(*) FROM reviews),(SELECT count(*) FROM observations),(SELECT count(*) FROM outbox_deliveries),(SELECT count(*) FROM manual_evidence)",
               []
             )

    assert {:ok, %{observations: [_]}} = Records.accept_plan(c.db, c.plan)
  end

  test "rollback taxonomy classifies foreign-key, check, not-null and lock_not_available distinctly",
       c do
    assert {:error, {:rollback, :constraint, "23503"}} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(
                 tx,
                 "INSERT INTO acquisitions (id,artifact_key,encounter_id,source_kind,principal,profile,state) VALUES ('a1',repeat('0',64),'missing-enc','browser','clinician','browser_microphone','capturing')",
                 []
               )
             end)

    assert {:error, {:rollback, :constraint, "23514"}} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(
                 tx,
                 "INSERT INTO acquisitions (id,artifact_key,encounter_id,source_kind,principal,profile,state) VALUES ('a2','not-hex','encounter','browser','clinician','browser_microphone','capturing')",
                 []
               )
             end)

    assert {:error, {:rollback, :constraint, "23502"}} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(tx, "INSERT INTO encounters (id) VALUES (NULL)", [])
             end)

    {:ok, lock_result} =
      Postgres.write(c.db, fn tx ->
        Postgrex.query!(tx, "SELECT id FROM encounters WHERE id=$1 FOR UPDATE", ["encounter"])

        Task.async(fn ->
          Postgres.write(c.db, fn tx2 ->
            Postgrex.query!(
              tx2,
              "SELECT id FROM encounters WHERE id=$1 FOR UPDATE NOWAIT",
              ["encounter"]
            )
          end)
        end)
        |> Task.await(5_000)
      end)

    assert {:error, {:rollback, :contention, "55P03"}} = lock_result
  end

  test "exact committed request replays after closure and a fresh timestamp cannot change its identity",
       c do
    assert {:ok, original} = Records.accept_plan(c.db, c.plan)
    assert {:ok, :ok} = Encounters.close(c.db, "encounter", "clinician")

    {:ok, later} =
      Review.plan(
        c.source,
        "clinician",
        "accept_request",
        %{"decision" => "accept"},
        ~U[2026-11-25 12:00:01Z]
      )

    assert later.request == c.plan.request and later.decided_at != c.plan.decided_at
    assert {:ok, ^original} = Records.accept_plan(c.db, later)

    {:ok, changed} =
      Review.plan(
        c.source,
        "clinician",
        "accept_request",
        %{"decision" => "reject"},
        ~U[2026-11-25 12:00:01Z]
      )

    assert {:error, :request_conflict} = Records.accept_plan(c.db, changed)

    {:ok, fresh} =
      Review.plan(
        c.source,
        "clinician",
        "another_request",
        %{"decision" => "accept"},
        ~U[2026-11-25 12:00:01Z]
      )

    assert {:ok, ^original} = Records.accept_plan(c.db, fresh)
    assert Records.member?(c.db, "encounter", "clinician", :clinician, :read)
    refute Records.member?(c.db, "encounter", "clinician", :clinician, :mutate)
  end

  test "different competing request identities cannot create a second decision", c do
    {:ok, other} =
      Review.plan(
        c.source,
        "clinician",
        "competing_request",
        %{"decision" => "reject"},
        ~U[2026-11-24 12:00:02Z]
      )

    results =
      [c.plan, other]
      |> Enum.map(fn plan -> Task.async(fn -> Records.accept_plan(c.db, plan) end) end)
      |> Enum.map(&Task.await(&1, 10_000))

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :review_conflict})) == 1
    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM reviews", [])

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(Postgres.pool(c.db), "UPDATE manual_evidence SET digest=$1", [
        String.duplicate("a", 64)
      ])
    end

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(Postgres.pool(c.db), "DELETE FROM reviews", [])
    end
  end

  test "acceptance first holds the encounter lock until all native rows commit, then closure is replay safe",
       c do
    parent = self()

    acceptance =
      Task.async(fn ->
        Postgrex.transaction(Postgres.pool(c.db), fn tx ->
          assert {:ok, outcome} = Records.accept_plan(tx, c.plan)
          send(parent, {:acceptance_locked, Postgres.backend_id(tx)})

          receive do
            :release -> outcome
          after
            10_000 -> raise "acceptance barrier was not released"
          end
        end)
      end)

    assert_receive {:acceptance_locked, backend}, 3000
    close = Task.async(fn -> Encounters.close(c.db, "encounter", "clinician") end)
    assert F.blocked_by?(c.db, backend)
    send(acceptance.pid, :release)
    assert {:ok, outcome} = Task.await(acceptance, 10_000)
    assert {:ok, :ok} = Task.await(close, 10_000)
    assert {:ok, ^outcome} = Records.accept_plan(c.db, c.plan)
  end

  test "closure first prevents every row of a competing new acceptance", c do
    parent = self()

    close =
      Task.async(fn ->
        Postgrex.transaction(Postgres.pool(c.db), fn tx ->
          assert {:ok, :ok} = Encounters.close(tx, "encounter", "clinician")
          send(parent, {:closure_locked, Postgres.backend_id(tx)})

          receive do
            :release -> :ok
          after
            10_000 -> raise "closure barrier was not released"
          end
        end)
      end)

    assert_receive {:closure_locked, backend}, 3000
    acceptance = Task.async(fn -> Records.accept_plan(c.db, c.plan) end)
    assert F.blocked_by?(c.db, backend)
    send(close.pid, :release)
    assert {:ok, :ok} = Task.await(close, 10_000)
    assert {:error, :unauthorized} = Task.await(acceptance, 10_000)

    assert [[0, 0, 0]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT (SELECT count(*) FROM reviews),(SELECT count(*) FROM observations),(SELECT count(*) FROM outbox_deliveries)",
               []
             )
  end

  test "migration serializes one schema without blocking an independent schema", c do
    second = F.database()
    caller = self()

    holder =
      Task.async(fn ->
        Postgrex.transaction(
          Postgres.pool(c.db),
          fn tx ->
            assert {:ok, :ok} = Postgres.migrate(tx, c.uuid)
            send(caller, {:migration_locked, Postgres.backend_id(tx)})

            receive do
              :release -> :ok
            after
              10_000 -> flunk("migration barrier was not released")
            end
          end,
          timeout: 10_000
        )
      end)

    try do
      assert_receive {:migration_locked, backend}, 3_000
      assert {:ok, :ok} = Postgres.migrate(second.db, second.uuid)
      same_schema = Task.async(fn -> Postgres.migrate(c.db, c.uuid) end)
      assert F.blocked_by?(c.db, backend)
      send(holder.pid, :release)
      assert {:ok, :ok} = Task.await(same_schema, 10_000)
    after
      send(holder.pid, :release)
      assert {:ok, :ok} = Task.await(holder, 10_000)
    end
  end

  test "explicit independent pools cannot read or mutate each other's namespace", c do
    second = F.database()
    F.encounter(second.db)
    other_source = F.manual(second.db, "manual", 81)
    assert c.db != second.db and c.schema != second.schema and c.uuid != second.uuid
    assert {:ok, %{observations: [_]}} = Records.accept_plan(c.db, c.plan)
    assert {:ok, ^other_source} = Records.manual(second.db, "encounter", "manual", "clinician")

    assert [[0, 0]] =
             AcquisitionSessions.rows(
               second.db,
               "SELECT (SELECT count(*) FROM reviews),(SELECT count(*) FROM outbox_deliveries)",
               []
             )

    assert {:ok, %{deployment_uuid: uuid}} = Postgres.identity(second.db)
    assert uuid == second.uuid
  end

  test "freeze, repair, retry, normalization and promotion read back lost COMMIT replies", c do
    {db, drop_flag} = commit_drop_proxy(c)
    assert_settlement_lifecycle_commit_drop(c, db, drop_flag)
  end

  test "finish classifies explicit integrity origins and refuses unclassified errors", c do
    assert {:ok, bind} = S.admit(c.db, F.device(c.db), F.hello("plx_spot_check"))
    assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    token = S.nonce()
    assert {:ok, ^token} = S.begin_settlement_work(c.db, bind.id, token)

    assert {:error, :unconfirmed_settlement_result} =
             S.finish_settlement_work(c.db, bind.id, token, {:error, :unclassified_bug})

    assert {:error, :unconfirmed_settlement_result} =
             S.finish_settlement_work(c.db, bind.id, token, {:error, {:unknown, :eio}})

    assert {:ok, :ok} =
             S.finish_settlement_work(c.db, bind.id, token, {:error, {:read_failed, :eacces}})

    assert [["settlement_pending", nil, "capacity", 0, 0, true, nil, nil]] =
             settlement_image(c.db, bind.id)

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE acquisitions SET settlement_next_due_at=clock_timestamp() WHERE id=$1",
      [bind.id]
    )

    token = S.nonce()
    assert {:ok, ^token} = S.begin_settlement_work(c.db, bind.id, token)

    assert {:ok, :ok} =
             S.finish_settlement_work(c.db, bind.id, token, {:error, :manifest_conflict})

    assert [["integrity_blocked", nil, "integrity", 1, 0, false, nil, nil]] =
             settlement_image(c.db, bind.id)
  end

  defp commit_drop_proxy(c, pool_size \\ 2) do
    uri = URI.parse(System.fetch_env!("DATABASE_URL"))
    pg_host = String.to_charlist(uri.host || "127.0.0.1")
    pg_port = uri.port || 5432

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, proxy_port} = :inet.port(listen)
    drop_flag = :atomics.new(1, [])
    parent = self()

    proxy =
      spawn_link(fn ->
        proxy_accept_loop(listen, pg_host, pg_port, drop_flag, parent)
      end)

    on_exit(fn ->
      :gen_tcp.close(listen)
      if Process.alive?(proxy), do: Process.exit(proxy, :kill)
    end)

    proxy_url = URI.to_string(%{uri | host: "127.0.0.1", port: proxy_port})

    pool =
      start_supervised!(
        {Postgres,
         url: proxy_url,
         pool_size: pool_size,
         parameters: [search_path: c.schema],
         after_connect_timeout: 5_000},
        id: :commit_drop_pool
      )

    db = Postgres.bootstrap(pool, c.schema)

    if pool_size == 2 do
      assert_proxy_spare_connection(db)
    else
      assert {:ok, [[_, _, _, _]]} = await_reconnect(db, 40)
    end

    {db, drop_flag}
  end

  test "TCP socket drop after server COMMIT returns commit_unknown while durable readback confirms commit",
       c do
    Postgrex.query!(
      Postgres.pool(c.db),
      "CREATE TABLE commit_drop_probe (id text PRIMARY KEY)",
      []
    )

    {db, drop_flag} = commit_drop_proxy(c)
    :atomics.put(drop_flag, 1, 1)

    assert {:error, :commit_unknown} =
             Postgres.write(db, fn tx ->
               Postgrex.query!(
                 tx,
                 "INSERT INTO commit_drop_probe (id) VALUES ('committed-row')",
                 []
               )
             end)

    assert_receive :proxy_dropped_commit_reply, 3_000

    assert {:ok, [["committed-row"]]} =
             Postgres.read(c.db, fn tx ->
               Postgrex.query!(tx, "SELECT id FROM commit_drop_probe", []).rows
             end)

    assert_proxy_spare_connection(db)
    assert_settlement_commit_drop(c, db, drop_flag)
    assert_inhibit_commit_drop(c, db, drop_flag)
  end

  for {cut, mode} <- [discarded: 7, committed: 4] do
    test "#{cut} finish COMMIT with unavailable readback reconciles only after reconnect", c do
      assert_finish_reconnect(c, unquote(cut), unquote(mode))
    end
  end

  defp assert_finish_reconnect(c, cut, mode) do
    {db, drop_flag} = commit_drop_proxy(c, 1)
    assert {:ok, bind} = S.admit(c.db, F.device(c.db), F.hello("plx_spot_check"))
    id = bind.id
    assert {:ok, _} = S.stop(c.db, "encounter", id, "clinician")
    token = S.nonce()
    assert {:ok, ^token} = S.begin_settlement_work(c.db, id, token)
    result = {:error, :verification_deadline}
    armed = ["settlement_pending", token, "work_started", 1, 0, true, nil, nil]
    retired = ["settlement_pending", nil, "capacity", 0, 0, true, nil, nil]
    assert [^armed] = settlement_image(c.db, id)
    armed_due = settlement_due(c.db, id)
    :atomics.put(drop_flag, 1, mode)

    cut_due =
      try do
        assert {:error, :commit_unknown} = S.finish_settlement_work(db, id, token, result)

        if cut == :discarded do
          assert_receive :proxy_discarded_commit, 3_000
          assert [^armed] = settlement_image(c.db, id)
          assert settlement_due(c.db, id) == armed_due
        else
          assert_receive :proxy_dropped_commit_reply, 3_000
          assert [^retired] = settlement_image(c.db, id)
        end

        due = settlement_due(c.db, id)
        assert :atomics.get(drop_flag, 1) == 6
        # The independent connection can see truth, but the actual finishing
        # lane cannot use it. Reconciliation must not assert a retirement.
        assert {:error, {:not_submitted, :unavailable}} =
                 S.reconcile_settlement_work(db, id, token, result)

        assert settlement_image(c.db, id) == [if(cut == :discarded, do: armed, else: retired)]
        assert settlement_due(c.db, id) == due
        due
      after
        :atomics.put(drop_flag, 1, 0)
      end

    assert {:ok, [[_, _, _, _]]} = await_reconnect(db, 100)
    expected = if cut == :discarded, do: :ok, else: :retired_no_claim
    assert {:ok, ^expected} = S.reconcile_settlement_work(db, id, token, result)
    assert [^retired] = settlement_image(c.db, id)
    due = settlement_due(c.db, id)
    if cut == :committed, do: assert(due == cut_due)
    assert {:ok, :retired_no_claim} = S.reconcile_settlement_work(db, id, token, result)
    assert [^retired] = settlement_image(c.db, id)
    assert settlement_due(c.db, id) == due
  end

  # Readback has no queue budget. Prove a second physical connection is
  # available before dropping replies on the connection executing COMMIT.
  defp assert_proxy_spare_connection(db) do
    assert {:ok, :ok} =
             Postgres.write(db, fn tx ->
               first = Postgrex.query!(tx, "SELECT pg_backend_pid()", []).rows
               assert {:ok, [[second, _, _, _]]} = await_reconnect(db, 40)
               refute first == [[second]]
               :ok
             end)
  end

  defp assert_settlement_commit_drop(c, proxy_db, drop_flag) do
    assert {:ok, bind} = S.admit(c.db, F.device(c.db), F.hello("plx_spot_check"))
    id = bind.id
    assert {:ok, _} = S.stop(c.db, "encounter", id, "clinician")
    token = S.nonce()

    add_check(c, "acquisitions", "test_no_arm", "settlement_run_id IS NULL")

    assert {:error, {:rollback, :constraint, "23514"}} =
             S.begin_settlement_work(proxy_db, id, token)

    assert [["settlement_pending", nil, nil, 0, 0, true, nil, nil]] = settlement_image(c.db, id)
    drop_check(c, "acquisitions", "test_no_arm")

    :atomics.put(drop_flag, 1, 3)
    assert {:error, :commit_unknown} = S.begin_settlement_work(proxy_db, id, token)
    assert_receive :proxy_discarded_commit, 3_000
    assert [["settlement_pending", nil, nil, 0, 0, true, nil, nil]] = settlement_image(c.db, id)
    due = settlement_due(c.db, id)

    assert {:ok, :retired_no_claim} =
             S.reconcile_settlement_work(
               c.db,
               id,
               token,
               {:error, :settlement_reservation_unconfirmed}
             )

    assert settlement_due(c.db, id) == due
    assert_proxy_spare_connection(proxy_db)

    :atomics.put(drop_flag, 1, 1)
    assert {:error, :commit_unknown} = S.begin_settlement_work(proxy_db, id, token)
    assert_receive :proxy_dropped_commit_reply, 3_000
    assert {:ok, ^token} = S.confirm_settlement_work(c.db, id, token)
    armed = ["settlement_pending", token, "work_started", 1, 0, true, nil, nil]
    assert [^armed] = settlement_image(c.db, id)
    assert_proxy_spare_connection(proxy_db)

    add_check(c, "acquisitions", "test_no_capacity", "settlement_failure_class <> 'capacity'")
    result = {:error, :verification_deadline}

    assert {:error, {:rollback, :constraint, "23514"}} =
             S.finish_settlement_work(proxy_db, id, token, result)

    assert [^armed] = settlement_image(c.db, id)
    drop_check(c, "acquisitions", "test_no_capacity")

    :atomics.put(drop_flag, 1, 3)
    assert {:error, :commit_unknown} = S.finish_settlement_work(proxy_db, id, token, result)
    assert_receive :proxy_discarded_commit, 3_000
    assert [^armed] = settlement_image(c.db, id)
    assert_proxy_spare_connection(proxy_db)

    :atomics.put(drop_flag, 1, 1)
    # No worker was started. Readback releases the retired claim without
    # asserting which transaction produced the current disposition.
    assert {:ok, :retired_no_claim} = S.finish_settlement_work(proxy_db, id, token, result)
    assert_receive :proxy_dropped_commit_reply, 3_000

    assert [["settlement_pending", nil, "capacity", 0, 0, true, nil, nil]] =
             settlement_image(c.db, id)

    assert {:error, :settlement_run_changed} = S.finish_settlement_work(c.db, id, token, result)
  end

  defp assert_settlement_lifecycle_commit_drop(c, proxy_db, drop_flag) do
    assert {:ok, bind} = S.admit(c.db, F.device(c.db), F.hello("plx_spot_check"))
    id = bind.id
    assert {:ok, _} = S.stop(c.db, "encounter", id, "clinician")
    deadline = System.monotonic_time(:millisecond) + 60_000
    token = S.nonce()
    assert {:ok, ^token} = S.begin_settlement_work(c.db, id, token)
    assert_proxy_spare_connection(proxy_db)

    # Freeze: discarded COMMIT rolls back; dropped COMMIT reply reads back exact frozen input.
    :atomics.put(drop_flag, 1, 3)
    assert {:error, :commit_unknown} = S.freeze_settlement(proxy_db, id, token, deadline)
    assert_receive :proxy_discarded_commit, 3_000

    assert [["settlement_pending", ^token, "work_started", 1, 0, true, nil, nil]] =
             settlement_image(c.db, id)

    assert_proxy_spare_connection(proxy_db)

    :atomics.put(drop_flag, 1, 1)

    assert {:ok, %{freeze_id: freeze_id, digest: frozen_digest, value: frozen_val}} =
             S.freeze_settlement(proxy_db, id, token, deadline)

    assert_receive :proxy_dropped_commit_reply, 3_000

    assert [["finalizing", ^token, "work_started", 1, 0, true, ^freeze_id, nil]] =
             settlement_image(c.db, id)

    assert_proxy_spare_connection(proxy_db)

    # Repairable finish: dropped COMMIT reply reads back without duplicate attempt increment.
    :atomics.put(drop_flag, 1, 1)

    assert {:ok, :retired_no_claim} =
             S.finish_settlement_work(proxy_db, id, token, {:error, :manifest_capacity})

    assert_receive :proxy_dropped_commit_reply, 3_000

    assert [["finalizing", nil, "repairable", 0, 1, true, ^freeze_id, nil]] =
             settlement_image(c.db, id)

    assert {:ok, :retired_no_claim} =
             S.reconcile_settlement_work(c.db, id, token, {:error, :manifest_capacity})

    assert_proxy_spare_connection(proxy_db)

    # Exhaust 2nd repairable attempt into verification_blocked, then test operator retry cutpoints.
    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE acquisitions SET settlement_next_due_at=clock_timestamp()-interval '1 second' WHERE id=$1",
      [id]
    )

    token2 = S.nonce()
    assert {:ok, ^token2} = S.begin_settlement_work(c.db, id, token2)
    assert {:ok, :ok} = S.finish_settlement_work(c.db, id, token2, {:error, :manifest_capacity})

    assert [["verification_blocked", nil, "repairable", 0, 2, false, ^freeze_id, nil]] =
             settlement_image(c.db, id)

    assert {:ok, :ok} =
             Encounters.browser_session(
               c.db,
               "retry_clinician",
               "encounter",
               "clinician",
               :clinician
             )

    assert {:error, :session_expired} =
             S.retry_verification(
               c.db,
               "encounter",
               id,
               {"clinician", "missing_session", c.uuid},
               frozen_digest
             )

    assert {:error, :retry_denied} =
             S.retry_verification(
               c.db,
               "encounter",
               id,
               {"clinician", "retry_clinician", "wrong"},
               frozen_digest
             )

    :atomics.put(drop_flag, 1, 3)

    assert {:error, :commit_unknown} =
             S.retry_verification(
               proxy_db,
               "encounter",
               id,
               {"clinician", "retry_clinician", c.uuid},
               frozen_digest
             )

    assert_receive :proxy_discarded_commit, 3_000

    assert [["verification_blocked", nil, "repairable", 0, 2, false, ^freeze_id, nil]] =
             settlement_image(c.db, id)

    assert_proxy_spare_connection(proxy_db)

    :atomics.put(drop_flag, 1, 1)

    assert {:ok, :ok} =
             S.retry_verification(
               proxy_db,
               "encounter",
               id,
               {"clinician", "retry_clinician", c.uuid},
               frozen_digest
             )

    assert_receive :proxy_dropped_commit_reply, 3_000
    assert [["finalizing", nil, nil, 0, 0, true, ^freeze_id, nil]] = settlement_image(c.db, id)
    # Delayed finish reconciliation after intervening operator retry recognizes retired state.
    assert {:ok, :retired_no_claim} =
             S.reconcile_settlement_work(c.db, id, token2, {:error, :manifest_capacity})

    assert_proxy_spare_connection(proxy_db)

    # Cold normalization & parked rearm cutpoints (no duplicate failure increments).
    for expected_failures <- 1..3 do
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE acquisitions SET settlement_next_due_at=clock_timestamp()-interval '1 second' WHERE id=$1",
        [id]
      )

      t = S.nonce()
      assert {:ok, ^t} = S.begin_settlement_work(c.db, id, t)

      if expected_failures == 3 do
        # Skip the initial read transaction listing armed runs.
        :atomics.put(drop_flag, 1, -3)
        assert {:error, :commit_unknown} = S.recover_interrupted_runs(proxy_db)
        assert_receive :proxy_discarded_commit, 3_000

        assert [["finalizing", ^t, "work_started", 3, 0, true, ^freeze_id, nil]] =
                 settlement_image(c.db, id)

        assert_proxy_spare_connection(proxy_db)

        :atomics.put(drop_flag, 1, -1)
        assert :ok = S.recover_interrupted_runs(proxy_db)
        assert_receive :proxy_dropped_commit_reply, 3_000
      else
        assert :ok = S.recover_interrupted_runs(c.db)
      end
    end

    assert [["finalizing", nil, "operator_retry_required", 3, 0, false, ^freeze_id, nil]] =
             settlement_image(c.db, id)

    assert_proxy_spare_connection(proxy_db)

    parked = {:parked, "finalizing", {freeze_id, frozen_digest}}
    :atomics.put(drop_flag, 1, 3)

    assert {:error, :commit_unknown} =
             S.retry_verification(
               proxy_db,
               "encounter",
               id,
               {"clinician", "retry_clinician", c.uuid},
               parked
             )

    assert_receive :proxy_discarded_commit, 3_000

    assert [["finalizing", nil, "operator_retry_required", 3, 0, false, ^freeze_id, nil]] =
             settlement_image(c.db, id)

    assert_proxy_spare_connection(proxy_db)

    :atomics.put(drop_flag, 1, 1)

    assert {:ok, :ok} =
             S.retry_verification(
               proxy_db,
               "encounter",
               id,
               {"clinician", "retry_clinician", c.uuid},
               parked
             )

    assert_receive :proxy_dropped_commit_reply, 3_000
    assert [["finalizing", nil, nil, 0, 0, true, ^freeze_id, nil]] = settlement_image(c.db, id)
    assert_proxy_spare_connection(proxy_db)

    # Promotion: discarded COMMIT rolls back; dropped COMMIT reply confirms exact manifest digest.
    token_p = S.nonce()
    assert {:ok, ^token_p} = S.begin_settlement_work(c.db, id, token_p)
    proof = plx_promotion_proof(id, token_p, freeze_id, frozen_digest, frozen_val)

    :atomics.put(drop_flag, 1, 3)
    assert {:error, :commit_unknown} = S.promote(proxy_db, id, proof, deadline)
    assert_receive :proxy_discarded_commit, 3_000

    assert [["finalizing", ^token_p, "work_started", 1, 0, true, ^freeze_id, nil]] =
             settlement_image(c.db, id)

    assert_proxy_spare_connection(proxy_db)

    :atomics.put(drop_flag, 1, 1)
    manifest_digest = proof.digest
    assert {:ok, ^manifest_digest} = S.promote(proxy_db, id, proof, deadline)
    assert_receive :proxy_dropped_commit_reply, 3_000

    assert [["sealed", nil, nil, 0, 0, false, ^freeze_id, ^manifest_digest]] =
             settlement_image(c.db, id)

    assert {:ok, :retired_no_claim} =
             S.reconcile_settlement_work(c.db, id, token2, {:error, :manifest_capacity})

    assert [["sealed", nil, nil, 0, 0, false, ^freeze_id, ^manifest_digest]] =
             settlement_image(c.db, id)

    assert {:ok, :retired_no_claim} =
             S.finish_settlement_work(
               c.db,
               id,
               token_p,
               {:error, {:promotion_unknown, manifest_digest}}
             )
  end

  test "integrity finish reads back a lost COMMIT reply", c do
    {proxy_db, drop_flag} = commit_drop_proxy(c)
    assert {:ok, bind} = S.admit(c.db, F.device(c.db), F.hello("plx_spot_check"))
    assert {:ok, _} = S.stop(c.db, "encounter", bind.id, "clinician")
    token = S.nonce()
    assert {:ok, ^token} = S.begin_settlement_work(c.db, bind.id, token)

    :atomics.put(drop_flag, 1, 1)

    assert {:ok, :retired_no_claim} =
             S.finish_settlement_work(proxy_db, bind.id, token, {:error, :manifest_conflict})

    assert_receive :proxy_dropped_commit_reply, 3_000

    assert [["integrity_blocked", nil, "integrity", 1, 0, false, nil, nil]] =
             settlement_image(c.db, bind.id)
  end

  defp plx_promotion_proof(id, run_id, freeze_id, frozen_digest, frozen_val) do
    root = Path.join(System.tmp_dir!(), "mf_store_promote_" <> S.nonce())
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    root_token = make_ref()

    owner =
      spawn_link(fn ->
        loop = fn recur ->
          receive do
            {:"$gen_call", from, {:med_ex_root_ownership, _}} ->
              GenServer.reply(from, {:ok, %{root: root, token: root_token}})
              recur.(recur)
          end
        end

        loop.(loop)
      end)

    on_exit(fn ->
      if Process.alive?(owner), do: Process.exit(owner, :normal)
      File.rm_rf(root)
    end)

    s = frozen_val["session"]

    manifest = %{
      "schema" => "medfabric.acquisition-manifest.v4",
      "freeze_id" => freeze_id,
      "frozen_digest" => frozen_digest,
      "acquisition" => id,
      "encounter" => s["encounter"],
      "source_kind" => s["source_kind"],
      "principal" => s["principal"],
      "profile" => s["profile"],
      "site" => s["site"],
      "boot" => s["boot"],
      "generation" => s["frozen_generation"],
      "repeat_of" => s["repeat_of"],
      "disposition" => frozen_val["disposition"],
      "streams" => %{},
      "facts" => frozen_val["facts"],
      "commands" => frozen_val["commands"],
      "authority" => frozen_val["authority"],
      "inventory" => frozen_val["inventory"],
      "defects" => [%{"code" => "empty_inventory"}]
    }

    %{
      root_owner: owner,
      run_id: run_id,
      root: root,
      root_token: root_token,
      freeze_id: freeze_id,
      frozen_digest: frozen_digest,
      outputs: %{},
      expected_receipts: %{},
      digest: MedEx.Serialization.digest(manifest),
      manifest: manifest
    }
  end

  defp settlement_due(db, id) do
    [[due]] = S.rows(db, "SELECT settlement_next_due_at FROM acquisitions WHERE id=$1", [id])
    due
  end

  defp settlement_image(db, id) do
    S.rows(
      db,
      """
      SELECT a.state, a.settlement_run_id, a.settlement_failure_class,
             a.settlement_failures, a.verification_attempts, a.settlement_next_due_at IS NOT NULL,
             f.freeze_id, m.digest
      FROM acquisitions a
      LEFT JOIN acquisition_frozen_inputs f ON f.acquisition_id = a.id
      LEFT JOIN acquisition_manifests m ON m.acquisition_id = a.id
      WHERE a.id = $1
      """,
      [id]
    )
  end

  defp assert_inhibit_commit_drop(c, proxy_db, drop_flag) do
    assert_proxy_spare_connection(proxy_db)
    wrong_uuid = "00000000-0000-4000-8000-000000000000"
    assert {:error, :restore_identity_conflict} = Recovery.block_integrity(proxy_db, wrong_uuid)
    add_check(c, "deployment_identity", "test_no_inhibit", "recovery_state <> 'blocked'")

    assert {:error, {:rollback, :constraint, "23514"}} =
             Recovery.block_integrity(proxy_db, c.uuid)

    assert {:error, :restore_identity_conflict} = Recovery.confirm_integrity_blocked(c.db, c.uuid)
    drop_check(c, "deployment_identity", "test_no_inhibit")

    :atomics.put(drop_flag, 1, 3)
    assert {:error, :commit_unknown} = Recovery.block_integrity(proxy_db, c.uuid)
    assert_receive :proxy_discarded_commit, 3_000
    assert {:error, :restore_identity_conflict} = Recovery.confirm_integrity_blocked(c.db, c.uuid)
    assert_proxy_spare_connection(proxy_db)

    :atomics.put(drop_flag, 1, 1)
    assert {:error, :commit_unknown} = Recovery.block_integrity(proxy_db, c.uuid)
    assert_receive :proxy_dropped_commit_reply, 3_000
    assert {:ok, :ok} = Recovery.confirm_integrity_blocked(c.db, c.uuid)

    [[cut]] =
      S.rows(c.db, "SELECT restored_cut_point FROM deployment_identity WHERE singleton", [])

    assert {:ok, %{deployment_uuid: uuid, cut_point: ^cut}} =
             Recovery.block_integrity(c.db, c.uuid)

    assert uuid == c.uuid

    assert {:error, :restore_identity_conflict} =
             Recovery.confirm_integrity_blocked(c.db, wrong_uuid)
  end

  defp add_check(c, table, name, check) do
    Postgrex.query!(
      Postgres.pool(c.db),
      "ALTER TABLE #{table} ADD CONSTRAINT #{name} CHECK (#{check})",
      []
    )
  end

  defp drop_check(c, table, name) do
    Postgrex.query!(Postgres.pool(c.db), "ALTER TABLE #{table} DROP CONSTRAINT #{name}", [])
  end

  test "concurrent DML and FK operations across encounter-first lock graph never deadlock", c do
    assert {:ok, :ok} =
             Encounters.browser_session(c.db, "lock_patient", "encounter", "patient", :patient)

    tasks =
      for i <- 1..6 do
        Task.async(fn ->
          {:ok, body} = Evidence.pulse_rate(70 + i, DateTime.utc_now(), "clinician")

          r1 = Records.put_manual(c.db, "encounter", "lock_m_#{i}", "clinician", body)

          r2 =
            AcquisitionSessions.create_browser(
              c.db,
              "encounter",
              "patient",
              "lock_patient",
              "page_#{i}",
              "req_#{i}"
            )

          {r1, r2}
        end)
      end

    results = Task.await_many(tasks, 10_000)

    for {r1, r2} <- results do
      refute match?({:error, {:rollback, :contention, "40P01"}}, r1)
      refute match?({:error, {:rollback, :contention, "40P01"}}, r2)
      assert match?({:ok, _}, r1)
    end
  end

  defp proxy_accept_loop(listen, pg_host, pg_port, drop_flag, parent) do
    case :gen_tcp.accept(listen) do
      {:ok, client} ->
        proxy_connect(client, pg_host, pg_port, drop_flag, parent)
        proxy_accept_loop(listen, pg_host, pg_port, drop_flag, parent)

      _ ->
        :ok
    end
  end

  defp proxy_connect(client, pg_host, pg_port, drop_flag, parent) do
    with false <- :atomics.get(drop_flag, 1) == 6,
         {:ok, server} <- :gen_tcp.connect(pg_host, pg_port, [:binary, active: false], 2_000) do
      spawn_link(fn -> proxy_c2s(client, server, drop_flag, parent) end)
      spawn_link(fn -> proxy_s2c(server, client, drop_flag, parent) end)
    else
      _ -> :gen_tcp.close(client)
    end
  end

  defp proxy_c2s(client, server, drop_flag, parent) do
    case :gen_tcp.recv(client, 0) do
      {:ok, data} ->
        forward_client_message(client, server, drop_flag, parent, data)

      _ ->
        :gen_tcp.close(server)
    end
  end

  defp forward_client_message(client, server, drop_flag, parent, data) do
    flag = :atomics.get(drop_flag, 1)
    commit? = :binary.match(data, "COMMIT") != :nomatch

    # 4/5: drop the server COMMIT reply and reject reconnect; 7: discard
    # before forwarding and reject reconnect. 6 lasts until the test clears it.
    if flag in [3, 7] and commit? do
      :atomics.put(drop_flag, 1, after_cut(flag))
      :gen_tcp.close(client)
      :gen_tcp.close(server)
      send(parent, :proxy_discarded_commit)
    else
      next_flag = forward_commit(flag)
      if commit? and next_flag != flag, do: :atomics.put(drop_flag, 1, next_flag)

      if flag == 8 and :binary.match(data, "ROLLBACK") != :nomatch,
        do: :atomics.put(drop_flag, 1, 9)

      :ok = :gen_tcp.send(server, data)
      proxy_c2s(client, server, drop_flag, parent)
    end
  end

  defp forward_commit(1), do: 2
  defp forward_commit(4), do: 5
  defp forward_commit(flag) when flag < 0, do: -flag
  defp forward_commit(flag), do: flag

  defp after_cut(flag) when flag in [5, 7], do: 6
  defp after_cut(_), do: 0

  defp proxy_s2c(server, client, drop_flag, parent) do
    case :gen_tcp.recv(server, 0) do
      {:ok, data} ->
        flag = :atomics.get(drop_flag, 1)

        cond do
          flag in [2, 5] and :binary.match(data, "COMMIT") != :nomatch ->
            :atomics.put(drop_flag, 1, after_cut(flag))
            :gen_tcp.close(client)
            :gen_tcp.close(server)
            send(parent, :proxy_dropped_commit_reply)

          flag == 9 and :binary.match(data, "ROLLBACK") != :nomatch ->
            :atomics.put(drop_flag, 1, 0)
            :gen_tcp.close(client)
            :gen_tcp.close(server)
            send(parent, :proxy_dropped_rollback_reply)

          true ->
            :ok = :gen_tcp.send(client, data)
            proxy_s2c(server, client, drop_flag, parent)
        end

      _ ->
        :gen_tcp.close(client)
    end
  end

  defp await_reconnect(db, attempts) do
    result =
      Postgres.write(db, fn tx ->
        Postgrex.query!(
          tx,
          "SELECT pg_backend_pid(), current_setting('synchronous_commit'), current_setting('fsync'), current_setting('full_page_writes')",
          []
        ).rows
      end)

    case result do
      {:error, {:not_submitted, :unavailable}} when attempts > 0 ->
        Process.sleep(50)
        await_reconnect(db, attempts - 1)

      other ->
        other
    end
  end
end
