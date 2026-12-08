Code.require_file("support/fixture.exs", __DIR__)

defmodule MedFabric.Store.DeviceAdmissionTest do
  # Each fixture owns its schema, deployment UUID and unnamed database pool.
  use ExUnit.Case, async: true
  alias MedEx.Serialization

  alias MedFabric.Store.{
    AcquisitionSessions,
    DeviceCommands,
    DeviceSessions,
    Encounters,
    MeasurementEvents,
    Postgres
  }

  alias MedFabric.Store.IntegrationFixture, as: F

  setup do
    fixture = F.database()
    F.encounter(fixture.db)
    principal = F.device(fixture.db)
    Map.put(fixture, :principal, principal)
  end

  test "fresh schema bootstrap is idempotent under concurrent startup and preserves native identity",
       c do
    tasks = for _ <- 1..2, do: Task.async(fn -> Postgres.migrate(c.db, c.uuid) end)
    assert Enum.map(tasks, &Task.await(&1, 10_000)) == [{:ok, :ok}, {:ok, :ok}]

    assert {:ok, %{deployment_uuid: uuid, revision: 3, recovery_state: "current"}} =
             Postgres.identity(c.db)

    assert uuid == c.uuid
    assert {:ok, "gateway"} = DeviceSessions.authenticate(c.db, String.duplicate("t", 48))
    assert {:error, :denied} = DeviceSessions.authenticate(c.db, String.duplicate("x", 48))

    assert {:error, {:rejected, :incompatible_deployment}} =
             Postgres.migrate(c.db, "00000000-0000-4000-8000-000000000099")

    assert [["acquisition_sessions"]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT tablename FROM pg_tables WHERE schemaname=current_schema() AND tablename='acquisition_sessions'",
               []
             )

    assert [] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT tablename FROM pg_tables WHERE schemaname=current_schema() AND tablename IN ('mf_schema_history','device_sessions','captures')",
               []
             )
  end

  @tag timeout: 120_000
  test "due recovery page excludes tracked acquisitions before the 64-row limit", c do
    ids =
      for n <- 1..65 do
        enc = "due_encounter_#{n}"
        id = "due_acquisition_#{n}"
        F.encounter(c.db, enc)

        assert {:ok, :ok} =
                 DeviceSessions.authorize(
                   c.db,
                   enc,
                   "gateway",
                   "plx_spot_check",
                   "Synthetic site",
                   "clinician"
                 )

        hello = Map.put(F.hello("plx_spot_check", id), "encounter", enc)
        assert {:ok, _} = AcquisitionSessions.admit(c.db, c.principal, hello)
        assert {:ok, _} = AcquisitionSessions.stop(c.db, enc, id, "clinician")
        id
      end

    assert {:ok, _} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(
                 tx,
                 """
                 UPDATE acquisitions SET settlement_next_due_at=clock_timestamp() - interval '1 second'
                 WHERE id=ANY($1::text[])
                 """,
                 [ids]
               )
             end)

    page = AcquisitionSessions.recovery_ids(c.db)
    assert length(page) == 64
    assert [last] = ids -- page
    assert AcquisitionSessions.recovery_ids(c.db, page) == [last]
    assert length(AcquisitionSessions.recovery_ids(c.db, Enum.take(page, 63))) == 2

    for id <- ids do
      token = AcquisitionSessions.nonce()
      assert {:ok, ^token} = AcquisitionSessions.begin_settlement_work(c.db, id, token)
    end

    assert AcquisitionSessions.recovery_ids(c.db) == []
    assert :ok = AcquisitionSessions.recover_interrupted_runs(c.db)
    refute AcquisitionSessions.stranded_runs?(c.db)

    readback = fn ->
      AcquisitionSessions.rows(
        c.db,
        """
        SELECT id,settlement_run_id,settlement_failure_class,settlement_failures,
               verification_attempts,settlement_next_due_at
        FROM acquisitions WHERE id=ANY($1::text[]) ORDER BY id
        """,
        [ids]
      )
    end

    assert length(image = readback.()) == 65

    assert Enum.all?(image, fn [_, token, class, failures, attempts, due] ->
             is_nil(token) and class == "interrupted_worker" and failures == 1 and attempts == 0 and
               not is_nil(due)
           end)

    assert :ok = AcquisitionSessions.recover_interrupted_runs(c.db)
    assert readback.() == image
  end

  test "paired, PLX and browser profiles coexist while same-profile admission remains exclusive",
       c do
    assert {:ok, paired} =
             AcquisitionSessions.admit(c.db, c.principal, F.hello("paired_exam", "paired"))

    assert {:ok, plx} =
             AcquisitionSessions.admit(c.db, c.principal, F.hello("plx_spot_check", "plx"))

    assert {:ok, :ok} =
             Encounters.browser_session(c.db, "patient_session", "encounter", "patient", :patient)

    assert {:ok, creation} =
             AcquisitionSessions.create_browser(
               c.db,
               "encounter",
               "patient",
               "patient_session",
               "page",
               "create_request"
             )

    browser_hello =
      F.hello("browser_microphone", creation.acquisition, "page", "patient")
      |> Map.put("creation", creation.creation)

    assert {:ok, browser} =
             AcquisitionSessions.admit(
               c.db,
               %{kind: :browser, id: "patient", session: "patient_session"},
               browser_hello
             )

    assert length(Enum.uniq([paired.id, plx.id, browser.id])) == 3

    tasks =
      for id <- ["competing_one", "competing_two"],
          do:
            Task.async(fn ->
              AcquisitionSessions.admit(c.db, c.principal, F.hello("paired_exam", id))
            end)

    assert Enum.map(tasks, &Task.await(&1, 10_000)) == [
             {:error, :active_profile_busy},
             {:error, :active_profile_busy}
           ]

    assert {:ok, %{phase: "settlement_pending"}} =
             AcquisitionSessions.stop(c.db, "encounter", paired.id, "clinician")

    assert {:error, :active_profile_busy} =
             AcquisitionSessions.admit(
               c.db,
               c.principal,
               F.hello("paired_exam", "during_finalization")
             )
  end

  test "generation rotation invalidates old admission, descriptor boot mismatch and changed source are refused",
       c do
    hello = F.hello()
    assert {:ok, old} = AcquisitionSessions.admit(c.db, c.principal, hello)
    assert {:ok, current} = AcquisitionSessions.admit(c.db, c.principal, hello)

    assert current.generation == old.generation + 1 and current.lease != old.lease and
             current.connection != old.connection

    assert {:error, :stale_binding} =
             AcquisitionSessions.scoped(c.db, old, fn _, _ ->
               flunk("obsolete binding executed")
             end)

    assert {:ok, :current} = AcquisitionSessions.scoped(c.db, current, fn _, _ -> :current end)

    assert {:error, :immutable_source_changed} =
             AcquisitionSessions.admit(
               c.db,
               c.principal,
               F.hello("paired_exam", "acquisition", "different_boot")
             )

    mismatched =
      put_in(
        hello,
        ["descriptors", "audio"],
        Serialization.to_map(F.spec("audio", "acquisition", "gateway", "different_boot"))
      )

    assert {:error, :invalid_hello} = AcquisitionSessions.admit(c.db, c.principal, mismatched)

    assert {:error, :unauthorized} =
             DeviceSessions.authorize(
               c.db,
               "encounter",
               "gateway",
               "paired_exam",
               "site",
               "other_actor"
             )

    assert {:ok, :ok} =
             DeviceSessions.revoke(c.db, "encounter", "gateway", "paired_exam", "clinician")

    assert {:error, :stale_binding} =
             AcquisitionSessions.scoped(c.db, current, fn _, _ ->
               flunk("revoked binding executed")
             end)

    assert {:error, :grant_denied} = AcquisitionSessions.admit(c.db, c.principal, hello)
  end

  test "admission near maximum lifetime grants only the remaining server authority", c do
    hello = F.hello()
    # Maximum lifetime is immutable source identity. Model a previously created
    # short-lived source at INSERT, without disabling or bypassing that guard.
    assert {:ok, :ok} =
             Postgrex.transaction(Postgres.pool(c.db), fn tx ->
               AcquisitionSessions.rows(
                 tx,
                 "INSERT INTO acquisitions(id,encounter_id,source_kind,principal,profile,state,artifact_key) VALUES($1,$2,'device',$3,$4,'capturing',encode(sha256(convert_to($1,'UTF8')),'hex'))",
                 [hello["acquisition"], hello["encounter"], c.principal.id, hello["profile"]]
               )

               AcquisitionSessions.rows(
                 tx,
                 "INSERT INTO acquisition_sessions(id,encounter_id,source_kind,principal,profile,device_id,boot,site,descriptors,lease_hash,expires_at,maximum_at) VALUES($1,$2,'device',$3,$4,$3,$5,$6,$7,$8,clock_timestamp()+interval '2 seconds',clock_timestamp()+interval '2 seconds')",
                 [
                   hello["acquisition"],
                   hello["encounter"],
                   c.principal.id,
                   hello["profile"],
                   hello["boot"],
                   "Synthetic anterior site",
                   hello["descriptors"],
                   MedEx.Serialization.sha256("initial_fixture_lease")
                 ]
               )

               :ok
             end)

    assert {:ok, resumed} = AcquisitionSessions.admit(c.db, c.principal, hello)
    assert resumed.authority_ms in 1..2000

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE acquisition_sessions SET expires_at=clock_timestamp()-interval '1 second' WHERE id=$1",
      [resumed.id]
    )

    assert {:error, :authority_ended} =
             AcquisitionSessions.heartbeat(c.db, resumed, "expired_poll")

    assert {:error, :authority_ended} = DeviceCommands.poll(c.db, resumed, "expired_command_poll")
  end

  test "repeated receipt is a no-op and never reopens a retired fence",
       c do
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, F.hello())

    {:ok, attempt} =
      AcquisitionSessions.scoped(
        c.db,
        bind,
        fn tx, s ->
          AcquisitionSessions.reserve_attempt(tx, s, "audio")
        end,
        :update
      )

    receipt = %MedEx.Receipt{
      stream_id: "audio",
      source_epoch: 0,
      fence: attempt.fence,
      descriptor_ref: F.hello()["descriptors"]["audio"]["descriptor_ref"],
      journal_id: "journal",
      journal_generation: 1,
      journal_digest: Serialization.sha256("initial"),
      durable_sequence: 0,
      durable_sample: 0
    }

    record = fn ->
      assert {:ok, ^receipt} =
               AcquisitionSessions.settlement(c.db, bind.id, fn tx, _ ->
                 AcquisitionSessions.record_receipt(tx, attempt.fence, receipt)
               end)

      AcquisitionSessions.rows(
        c.db,
        "SELECT xmin::text,attempt_state FROM stream_attempts WHERE fence=$1",
        [attempt.fence]
      )
    end

    assert [[version, "open"]] = record.()
    assert [[^version, "open"]] = record.()

    assert {:ok, _} =
             AcquisitionSessions.settlement(c.db, bind.id, fn tx, _ ->
               AcquisitionSessions.mark_attempt(tx, attempt.fence, "quiescent")
             end)

    assert [[retired_version, "quiescent"]] = record.()
    refute retired_version == version
    assert [[^retired_version, "quiescent"]] = record.()
  end

  test "a quiescent used fence needs a new admission generation before another writable attempt",
       c do
    hello = F.hello()
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, hello)

    assert {:ok, first} =
             AcquisitionSessions.scoped(
               c.db,
               bind,
               fn tx, s -> AcquisitionSessions.reserve_attempt(tx, s, "audio") end,
               :update
             )

    assert {:ok, ^first} =
             AcquisitionSessions.scoped(
               c.db,
               bind,
               fn tx, s -> AcquisitionSessions.reserve_attempt(tx, s, "audio") end,
               :update
             )

    assert {:ok, _} =
             AcquisitionSessions.scoped(
               c.db,
               bind,
               fn tx, _ -> AcquisitionSessions.mark_attempt(tx, first.fence, "quiescent") end,
               :update
             )

    assert {:error, :readmission_required} =
             AcquisitionSessions.scoped(
               c.db,
               bind,
               fn tx, s -> AcquisitionSessions.reserve_attempt(tx, s, "audio") end,
               :update
             )

    {:ok, next_bind} = AcquisitionSessions.admit(c.db, c.principal, hello)

    assert {:ok, next} =
             AcquisitionSessions.scoped(
               c.db,
               next_bind,
               fn tx, s -> AcquisitionSessions.reserve_attempt(tx, s, "audio") end,
               :update
             )

    assert next.fence != first.fence and next.generation == first.generation + 1
  end

  test "paired reservations take the write scope before locking attempt history", c do
    hello = F.hello()
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, hello)
    parent = self()

    reader =
      Task.async(fn ->
        AcquisitionSessions.status_scoped(c.db, bind, fn tx, _ ->
          send(parent, {:shared_scope, Postgres.backend_id(tx)})

          receive do
            :release -> :ok
          after
            2_000 -> raise "shared scope barrier was not released"
          end
        end)
      end)

    assert_receive {:shared_scope, backend}, 1_000

    reservations =
      for stream <- ["audio", "ecg"] do
        Task.async(fn ->
          digest = hello["descriptors"][stream]["descriptor_ref"]
          AcquisitionSessions.reserve_stream(c.db, bind, stream, digest)
        end)
      end

    assert F.blocked_by?(c.db, backend)

    assert [[true]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT bool_and(query=$2) FROM pg_stat_activity WHERE $1::integer=ANY(pg_blocking_pids(pid))",
               [
                 backend,
                 "SELECT state,source_kind,principal,profile,parent_acquisition_id FROM acquisitions WHERE id=$1 FOR UPDATE"
               ]
             )

    send(reader.pid, :release)
    assert {:ok, :ok} = Task.await(reader, 3_000)

    assert [{:ok, {audio, _, []}}, {:ok, {ecg, _, []}}] =
             Enum.map(reservations, &Task.await(&1, 3_000))

    assert audio.number == 1 and ecg.number == 2
    assert audio.generation == bind.generation and ecg.generation == bind.generation
    refute audio.fence == ecg.fence
  end

  test "shared admission scope and rotation follow encounter-first exclusion without grant lock inversion",
       c do
    hello = F.hello()
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, hello)
    parent = self()

    holder =
      Task.async(fn ->
        AcquisitionSessions.scoped(c.db, bind, fn tx, _ ->
          send(parent, {:admission_locked, Postgres.backend_id(tx)})

          receive do
            :read_grant ->
              AcquisitionSessions.rows(
                tx,
                "SELECT site FROM device_grants WHERE encounter_id='encounter' AND device_id='gateway' AND profile='paired_exam' FOR SHARE",
                []
              )
          after
            10_000 -> raise "admission barrier was not released"
          end
        end)
      end)

    assert_receive {:admission_locked, backend}, 3000
    rotation = Task.async(fn -> AcquisitionSessions.admit(c.db, c.principal, hello) end)
    assert F.blocked_by?(c.db, backend)
    send(holder.pid, :read_grant)
    assert {:ok, [["Synthetic anterior site"]]} = Task.await(holder, 10_000)
    assert {:ok, rotated} = Task.await(rotation, 10_000)
    assert rotated.generation == bind.generation + 1

    assert {:error, :stale_binding} =
             AcquisitionSessions.scoped(c.db, bind, fn _, _ -> :obsolete end)
  end

  test "same-acquisition lock waits time out without pretending revoke or renewal succeeded", c do
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, F.hello())
    parent = self()

    holder =
      Task.async(fn ->
        AcquisitionSessions.scoped(
          c.db,
          bind,
          fn tx, _ ->
            send(parent, {:locked, Postgres.backend_id(tx)})

            receive do
              :release -> :settled
            after
              1_800 -> :settled
            end
          end,
          :update
        )
      end)

    assert_receive {:locked, _}, 1_000

    assert {:error, {:rollback, :contention, "55P03"}} =
             AcquisitionSessions.heartbeat(c.db, bind, "waiter")

    send(holder.pid, :release)
    assert {:ok, :settled} = Task.await(holder, 3_000)

    assert {:ok, %{remaining_ms: remaining}} =
             AcquisitionSessions.heartbeat(c.db, bind, "after_return")

    assert remaining > 0

    assert {:ok, :ok} =
             DeviceSessions.revoke(c.db, "encounter", "gateway", "paired_exam", "clinician")

    assert {:error, :stale_binding} = AcquisitionSessions.heartbeat(c.db, bind, "after_revoke")
  end

  test "early PLX declaration commits without freezing, survives readmission and cannot change",
       c do
    hello = F.hello("plx_spot_check", "plx")
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, hello)
    first = F.event(bind.id)
    second = F.event(bind.id, "event_two", 1)
    inventory = Enum.map([first, second], &[&1["event_id"], Serialization.digest(&1)])
    final = %{"count" => "2", "digest" => Serialization.digest(inventory)}
    clock = %{"fixture" => "explicit_clock"}

    for invalid <- [Map.put(final, "count", "4097"), Map.put(final, "digest", "invalid")] do
      assert {:error, :invalid_inventory} =
               AcquisitionSessions.accept_final(c.db, bind, invalid, clock)
    end

    assert {:error, :inventory_pending} =
             AcquisitionSessions.accept_final(c.db, bind, final, clock)

    sql =
      "SELECT a.state,s.final_inventory,s.frozen_at,a.evidence_bytes,a.fact_count FROM acquisitions a JOIN acquisition_sessions s USING(id) WHERE a.id=$1"

    before = AcquisitionSessions.rows(c.db, sql, [bind.id])
    assert [["capturing", ^final, nil, _, _]] = before

    assert {:error, :inventory_pending} =
             AcquisitionSessions.accept_final(c.db, bind, final, clock)

    assert AcquisitionSessions.rows(c.db, sql, [bind.id]) == before
    assert {:ok, ack} = MeasurementEvents.put(c.db, bind, first)

    {:ok, resumed} = AcquisitionSessions.admit(c.db, c.principal, hello)
    assert {:error, :stale_binding} = AcquisitionSessions.accept_final(c.db, bind, final, clock)
    assert {:ok, %{phase: "capturing"}} = AcquisitionSessions.completed(c.db, resumed, final)

    assert {:error, :finish_conflict} =
             AcquisitionSessions.accept_final(c.db, resumed, Map.put(final, "count", "1"), clock)

    assert {:error, :inventory_pending} =
             AcquisitionSessions.accept_final(c.db, resumed, final, clock)

    assert {:ok, ^ack} = MeasurementEvents.put(c.db, resumed, first)

    assert {:error, :inventory_conflict} =
             MeasurementEvents.put(c.db, resumed, F.event(bind.id, "outside", 2))

    assert {:ok, _} = MeasurementEvents.put(c.db, resumed, second)

    assert {:ok, %{phase: "settlement_pending"}} =
             AcquisitionSessions.accept_final(c.db, resumed, final, clock)

    assert {:ok, _} =
             AcquisitionSessions.settlement(c.db, bind.id, fn tx, s ->
               AcquisitionSessions.freeze(tx, s)
             end)

    assert [["finalizing", ^final, frozen, _, _]] = AcquisitionSessions.rows(c.db, sql, [bind.id])
    refute is_nil(frozen)
    assert {:error, :frozen_evidence} = MeasurementEvents.put(c.db, resumed, second)
  end

  test "authority loss settles the actual PLX prefix and preserves the early declaration", c do
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, F.hello("plx_spot_check", "plx"))
    first = F.event(bind.id)
    second = F.event(bind.id, "event_two", 1)
    prefix = [[first["event_id"], Serialization.digest(first)]]
    inventory = prefix ++ [[second["event_id"], Serialization.digest(second)]]
    final = %{"count" => "2", "digest" => Serialization.digest(inventory)}
    clock = %{"fixture" => "explicit_clock"}

    assert {:error, :inventory_pending} =
             AcquisitionSessions.accept_final(c.db, bind, final, clock)

    assert {:ok, _} = MeasurementEvents.put(c.db, bind, first)

    assert {:ok, :ok} =
             DeviceSessions.revoke(c.db, "encounter", "gateway", "plx_spot_check", "clinician")

    assert {:ok, %{phase: "settlement_pending"}} =
             AcquisitionSessions.expire(c.db, bind.id, clock)

    expected = %{"count" => "1", "digest" => Serialization.digest(prefix)}

    assert [["settlement_pending", "interrupted", ^expected]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT a.state,a.disposition,s.final_inventory FROM acquisitions a JOIN acquisition_sessions s USING(id) WHERE a.id=$1",
               [bind.id]
             )

    assert [[^final]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT fact FROM acquisition_facts WHERE acquisition_id=$1 AND kind='declared_inventory'",
               [bind.id]
             )

    assert {:ok, _} =
             AcquisitionSessions.settlement(c.db, bind.id, fn tx, s ->
               AcquisitionSessions.freeze(tx, s)
             end)

    assert [[1]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT count(*) FROM measurement_events WHERE acquisition_id=$1",
               [bind.id]
             )
  end

  test "typed PLX events replay exactly and conflicting identities cannot alter the frozen inventory",
       c do
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, F.hello("plx_spot_check", "plx"))
    event = F.event(bind.id)
    assert {:ok, ack} = MeasurementEvents.put(c.db, bind, event)
    assert ack.event_id == event["event_id"] and ack.fingerprint == Serialization.digest(event)
    assert {:ok, ^ack} = MeasurementEvents.put(c.db, bind, event)

    assert {:error, :event_conflict} =
             MeasurementEvents.put(c.db, bind, F.event(bind.id, "event_one", 0, 730))

    assert {:error, :event_conflict} =
             MeasurementEvents.put(c.db, bind, F.event(bind.id, "other_id", 0))

    final = %{
      "count" => "1",
      "digest" => Serialization.digest([[event["event_id"], ack.fingerprint]])
    }

    assert {:ok, %{phase: "settlement_pending"}} =
             AcquisitionSessions.accept_final(c.db, bind, final, %{"fixture" => "explicit_clock"})

    assert {:ok, _} =
             AcquisitionSessions.settlement(c.db, bind.id, fn tx, s ->
               AcquisitionSessions.freeze(tx, s)
             end)

    assert {:error, :frozen_evidence} = MeasurementEvents.put(c.db, bind, event)

    assert {:error, :frozen_evidence} =
             MeasurementEvents.put(c.db, bind, F.event(bind.id, "late_event", 1))

    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM measurement_events", [])

    assert_raise Postgrex.Error, fn ->
      Postgrex.query!(Postgres.pool(c.db), "DELETE FROM measurement_events", [])
    end
  end

  test "concurrent identical command keys return one authorized command", c do
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, F.hello())
    key = AcquisitionSessions.nonce()

    request = fn actor, request_id, gain ->
      DeviceCommands.request(c.db, "encounter", bind.id, actor, request_id, gain)
    end

    tasks = for _ <- 1..2, do: Task.async(fn -> request.("clinician", key, "half") end)

    assert [{:ok, %{id: id, state: "requested"}}, {:ok, %{id: id, state: "requested"}}] =
             Enum.map(tasks, &Task.await(&1, 10_000))

    assert {:error, :unauthorized} = request.("other_actor", key, "half")
    assert {:error, :unauthorized} = request.("other_actor", AcquisitionSessions.nonce(), "half")
    assert {:error, :request_conflict} = request.("clinician", key, "unity")

    assert [[^id, ^key]] =
             AcquisitionSessions.rows(c.db, "SELECT id,request_id FROM device_commands", [])

    assert {:ok, %{"command" => %{"id" => ^id}}} = DeviceCommands.poll(c.db, bind, "poll")
    assert {:ok, %{id: ^id, state: "dispatching"}} = request.("clinician", key, "half")
    assert {:error, :unauthorized} = request.("other_actor", key, "half")
  end

  test "timed-out command requires exact historical application and preserves an unknown sample boundary",
       c do
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, F.hello())

    assert {:ok, %{id: _}} =
             DeviceCommands.request(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               AcquisitionSessions.nonce(),
               "half"
             )

    assert {:ok,
            %{
              "type" => "command",
              "nonce" => "first_poll",
              "command" => command,
              "command_remaining_ms" => remaining
            }} = DeviceCommands.poll(c.db, bind, "first_poll")

    assert remaining in 1..30_000
    assert command["boot"] == bind.boot and command["generation"] == to_string(bind.generation)

    assert {:error, :reconciliation_required} =
             DeviceCommands.request(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               AcquisitionSessions.nonce(),
               "unity"
             )

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE device_commands SET updated_at=clock_timestamp()-interval '4 seconds' WHERE id=$1",
      [command["id"]]
    )

    assert {:ok, %{"type" => "state_query", "id" => id}} =
             DeviceCommands.poll(c.db, bind, "readback_poll")

    assert id == command["id"]

    assert {:error, :command_conflict} =
             DeviceCommands.result(c.db, bind, %{
               "id" => id,
               "gain" => "half",
               "expected_epoch" => "0",
               "epoch" => "1",
               "status" => "applied"
             })

    result = F.applied(command, "unknown")

    for {key, value} <- [
          {"fingerprint", String.duplicate("f", 64)},
          {"boot", "another_boot"},
          {"target", "raw_source"},
          {"generation", "0"},
          {"epoch", "2"}
        ] do
      assert {:error, :command_conflict} =
               DeviceCommands.result(c.db, bind, Map.put(result, key, value))
    end

    assert {:ok, :ok} = DeviceCommands.result(c.db, bind, result)
    assert {:ok, :ok} = DeviceCommands.result(c.db, bind, result)

    assert [["applied", ^result]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT state,result FROM device_commands WHERE id=$1",
               [id]
             )

    assert [
             ["command_requested"],
             ["command_dispatching"],
             ["command_outcome_unknown"],
             ["command_applied"]
           ] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT kind FROM acquisition_facts WHERE acquisition_id=$1 ORDER BY ordinal",
               [bind.id]
             )

    assert {:ok, %{id: _}} =
             DeviceCommands.request(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               AcquisitionSessions.nonce(),
               "unity"
             )

    assert {:ok, %{"command" => %{"expected_epoch" => "1"}}} =
             DeviceCommands.poll(c.db, bind, "next_poll")
  end

  test "expired requested command is known rejected and readback attempts remain bounded", c do
    {:ok, bind} = AcquisitionSessions.admit(c.db, c.principal, F.hello())

    assert {:ok, %{id: _}} =
             DeviceCommands.request(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               AcquisitionSessions.nonce(),
               "half"
             )

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE device_commands SET expires_at=clock_timestamp()-interval '1 second' WHERE acquisition_id=$1",
      [bind.id]
    )

    assert {:ok, %{"type" => "heartbeat_reply"}} =
             DeviceCommands.poll(c.db, bind, "expired_request")

    assert [["rejected", %{"reason" => "expired_before_dispatch"}]] =
             AcquisitionSessions.rows(c.db, "SELECT state,result FROM device_commands", [])

    assert {:ok, %{id: _}} =
             DeviceCommands.request(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               AcquisitionSessions.nonce(),
               "unity"
             )

    {:ok, %{"command" => command}} = DeviceCommands.poll(c.db, bind, "dispatch")

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE device_commands SET updated_at=clock_timestamp()-interval '4 seconds' WHERE id=$1",
      [command["id"]]
    )

    assert {:ok, %{"type" => "state_query"}} = DeviceCommands.poll(c.db, bind, "timeout")

    for n <- 1..3 do
      Postgrex.query!(
        Postgres.pool(c.db),
        "UPDATE device_commands SET updated_at=clock_timestamp()-interval '2 seconds' WHERE id=$1",
        [command["id"]]
      )

      assert {:ok, %{"type" => "state_query"}} = DeviceCommands.poll(c.db, bind, "query_#{n}")
    end

    Postgrex.query!(
      Postgres.pool(c.db),
      "UPDATE device_commands SET updated_at=clock_timestamp()-interval '2 seconds' WHERE id=$1",
      [command["id"]]
    )

    assert {:ok, %{"type" => "heartbeat_reply"}} =
             DeviceCommands.poll(c.db, bind, "query_exhausted")

    assert [[3, "outcome_unknown"]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT readback_count,state FROM device_commands WHERE id=$1",
               [command["id"]]
             )
  end

  test "freeze records undispatched rejection or dispatched unknown exactly once and refuses late result",
       c do
    for dispatched? <- [false, true] do
      # Separate fixture namespace permits the same profile while retaining
      # both immutable source histories and exercising the public Store path.
      local = if dispatched?, do: F.database(), else: c

      if dispatched? do
        F.encounter(local.db)
        F.device(local.db)
      end

      {:ok, bind} = AcquisitionSessions.admit(local.db, c.principal, F.hello())

      assert {:ok, %{id: _}} =
               DeviceCommands.request(
                 local.db,
                 "encounter",
                 bind.id,
                 "clinician",
                 AcquisitionSessions.nonce(),
                 "half"
               )

      command =
        if dispatched? do
          {:ok, %{"command" => command}} = DeviceCommands.poll(local.db, bind, "dispatch")
          command
        end

      assert {:ok, %{phase: "settlement_pending"}} =
               AcquisitionSessions.stop(local.db, "encounter", bind.id, "clinician")

      {:ok, before} =
        AcquisitionSessions.settlement(local.db, bind.id, fn tx, _ ->
          AcquisitionSessions.facts(tx, bind.id)
        end)

      assert {:ok, %{phase: "settlement_pending"}} =
               AcquisitionSessions.completed(local.db, bind, %{})

      {:ok, after_retry} =
        AcquisitionSessions.settlement(local.db, bind.id, fn tx, _ ->
          AcquisitionSessions.facts(tx, bind.id)
        end)

      assert after_retry == before
      expected = if dispatched?, do: "outcome_unknown", else: "rejected"

      assert [[^expected]] =
               AcquisitionSessions.rows(local.db, "SELECT state FROM device_commands", [])

      if command,
        do:
          assert(
            {:error, :frozen_evidence} = DeviceCommands.result(local.db, bind, F.applied(command))
          )

      assert {:error, :inactive} =
               DeviceCommands.request(
                 local.db,
                 "encounter",
                 bind.id,
                 "clinician",
                 AcquisitionSessions.nonce(),
                 "unity"
               )
    end
  end
end
