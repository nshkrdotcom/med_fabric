Code.require_file("support/fixture.exs", __DIR__)

defmodule MedFabric.Store.PostgresTest do
  # Each fixture owns its schema, deployment UUID and unnamed database pool.
  use ExUnit.Case, async: true
  alias MedFabric.Domain.{Evidence, Review}
  alias MedFabric.Store.{AcquisitionSessions, Encounters, Postgres, Records}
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

    send(first, :release)
    send(second, :release)
    assert Enum.map(holders, &Task.await(&1, 2_000)) == [{:ok, :ok}, {:ok, :ok}]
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

  test "TCP socket drop after server COMMIT returns commit_unknown while durable readback confirms commit",
       c do
    Postgrex.query!(
      Postgres.pool(c.db),
      "CREATE TABLE commit_drop_probe (id text PRIMARY KEY)",
      []
    )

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
         pool_size: 1,
         parameters: [search_path: c.schema],
         after_connect_timeout: 5_000},
        id: :commit_drop_pool
      )

    db = Postgres.bootstrap(pool, c.schema)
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
    case :gen_tcp.accept(listen, 5_000) do
      {:ok, client} ->
        proxy_connect(client, pg_host, pg_port, drop_flag, parent)
        proxy_accept_loop(listen, pg_host, pg_port, drop_flag, parent)

      _ ->
        :ok
    end
  end

  defp proxy_connect(client, pg_host, pg_port, drop_flag, parent) do
    case :gen_tcp.connect(pg_host, pg_port, [:binary, active: false], 2_000) do
      {:ok, server} ->
        spawn_link(fn -> proxy_c2s(client, server, drop_flag, parent) end)
        spawn_link(fn -> proxy_s2c(server, client, drop_flag, parent) end)

      _ ->
        :gen_tcp.close(client)
    end
  end

  defp proxy_c2s(client, server, drop_flag, parent) do
    case :gen_tcp.recv(client, 0) do
      {:ok, data} ->
        :ok = :gen_tcp.send(server, data)

        if :atomics.get(drop_flag, 1) == 1 and :binary.match(data, "COMMIT") != :nomatch do
          :atomics.put(drop_flag, 1, 2)
        end

        proxy_c2s(client, server, drop_flag, parent)

      _ ->
        :gen_tcp.close(server)
    end
  end

  defp proxy_s2c(server, client, drop_flag, parent) do
    case :gen_tcp.recv(server, 0) do
      {:ok, data} ->
        if :atomics.get(drop_flag, 1) == 2 and :binary.match(data, "COMMIT") != :nomatch do
          :atomics.put(drop_flag, 1, 0)
          :gen_tcp.close(client)
          :gen_tcp.close(server)
          send(parent, :proxy_dropped_commit_reply)
        else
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
