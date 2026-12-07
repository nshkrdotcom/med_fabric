Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.ReadLaneConsumersTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false
  import Phoenix.ChannelTest
  alias MedFabric.Exam
  alias MedFabric.Exam.{Context, IntegrationFixtures}
  alias MedFabric.ExamWeb.{DeviceLive, Endpoint, ExamLive, TalkbackChannel, UserSocket}
  alias MedFabric.Store.{AcquisitionSessions, DeviceSessions, Encounters, Postgres, Records}
  alias Phoenix.HTML.Safe
  @endpoint Endpoint
  @proxy_secret "synthetic-a06-proxy-secret"
  @moduletag timeout: 45_000
  @trace_mfas [
    {Postgres, :read, 3},
    {Postgres, :write, 3},
    {Postgrex, :transaction, 3},
    {Postgrex, :query!, 4},
    {DeviceSessions, :list, 1},
    {Records, :list, 3},
    {Records, :member?, 5},
    {Encounters, :authority_remaining, 5},
    {AcquisitionSessions, :authorize_browser!, 7}
  ]

  setup context, do: IntegrationFixtures.trusted_tmp(context)

  setup %{tmp_dir: root} do
    # Actual Application/global names, in a new owned database. No alternate
    # Context function, mock transaction, or replacement SQL owner is installed.
    url = System.fetch_env!("DATABASE_URL")
    database = "mf_a06_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    {:ok, admin} = Postgres.start_link(url: url)
    Postgrex.query!(admin, "CREATE DATABASE " <> database, [])
    GenServer.stop(admin)
    previous_lab = Application.get_env(:mf_exam, :lab)
    previous_sidecar = Application.get_env(:mf_exam, :sidecar)
    :ok = Application.stop(:mf_exam)
    database_url = %{URI.parse(url) | path: "/" <> database} |> URI.to_string()

    on_exit(fn ->
      Application.stop(:mf_exam)
      restore_env(:lab, previous_lab)
      restore_env(:sidecar, previous_sidecar)
      {:ok, cleanup} = Postgres.start_link(url: url)
      Postgrex.query!(cleanup, "DROP DATABASE " <> database <> " WITH (FORCE)", [])
      GenServer.stop(cleanup)
      {:ok, _} = Application.ensure_all_started(:mf_exam)
    end)

    Application.delete_env(:mf_exam, :sidecar)

    Application.put_env(:mf_exam, :lab, %{
      artifact_dir: root,
      deployment_uuid: "00000000-0000-4000-8000-000000000002",
      database_url: database_url,
      local?: false,
      proxy_secret: @proxy_secret,
      turn: %{urls: [], secret: "synthetic-turn-unused", relay?: false},
      encounters: %{
        "encounter" => %{
          "exam" => "encounter",
          "patient_actor" => "patient",
          "clinician_actor" => "clinician"
        }
      }
    })

    {:ok, _} = Application.ensure_all_started(:mf_exam)
    # Keep autonomous expiry/delivery/finalization outside this caller trace.
    {:runtime, runtime, _, _} =
      List.keyfind(Supervisor.which_children(Exam.Supervisor), :runtime, 0)

    {:background, background, _, _} =
      List.keyfind(Supervisor.which_children(runtime), :background, 0)

    {:settlement, settlement, _, _} =
      List.keyfind(Supervisor.which_children(background), :settlement, 0)

    workers =
      for {_, pid, :worker, _} <-
            Supervisor.which_children(background) ++ Supervisor.which_children(settlement),
          is_pid(pid),
          do: pid

    # Suspend the actual autonomous workers, not their supervisor. Resume
    # them before the registered application cleanup stops the runtime.
    for pid <- workers, do: :ok = :sys.suspend(pid)

    on_exit(fn ->
      for pid <- workers, Process.alive?(pid), do: :ok = :sys.resume(pid)
    end)

    c = Exam.context()
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    {_device, _hello} = IntegrationFixtures.device(c)

    {:ok, :ok} =
      Encounters.browser_session(c.db, "clinician_session", "encounter", "clinician", :clinician)

    {:ok, _} = Exam.pulse("encounter", "clinician", "pulse_76", 76, c)
    %{context: c, bind: bind, spec: spec}
  end

  test "a clinician can open and close verified evidence omitted by the list budget", %{
    context: c,
    bind: bind,
    spec: spec
  } do
    alias MedFabric.Exam.AcquisitionIngress
    {:ok, ingress, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(ingress, {:frame, IntegrationFixtures.frame()})
    {:ok, _} = AcquisitionIngress.call(ingress, :checkpoint)
    {:ok, _} = AcquisitionIngress.call(ingress, {:finish, "1", "2", nil})
    {:ok, digest} = IntegrationFixtures.finalize(c, bind)

    {:ok, socket} =
      DeviceLive.mount(%{"encounter_id" => "encounter"}, session(), live_socket(DeviceLive))

    {:ok, rows} = AcquisitionSessions.list(Context.reads(c), "encounter", "clinician", 0)
    socket = Phoenix.Component.assign(socket, :rows, Enum.map(rows, &Map.put(&1, :live, nil)))
    assert Enum.any?(rows, &(&1.digest == digest and is_nil(&1.manifest)))

    render = fn s ->
      DeviceLive.render(s.assigns) |> Safe.to_iodata() |> IO.iodata_to_binary()
    end

    assert render.(socket) =~ "Open evidence for review"
    {:noreply, opened} = DeviceLive.handle_event("open-evidence", %{"id" => bind.id}, socket)
    assert Map.has_key?(opened.assigns.opened_evidence, {bind.id, digest})
    assert render.(opened) =~ "Verified segment"
    {:noreply, closed} = DeviceLive.handle_event("close-evidence", %{}, opened)
    assert closed.assigns.opened_evidence == %{}
  end

  test "DeviceLive and DeviceAction expose authorized parked and verification-blocked retry", %{
    context: c
  } do
    {plx, _} = IntegrationFixtures.device(c, "plx_spot_check", "plx_retry")
    assert {:ok, _} = AcquisitionSessions.stop(c.db, "encounter", plx.id, "clinician")
    {:ok, frozen} = IntegrationFixtures.freeze_fixture(c, plx.id)

    for n <- 1..3 do
      _ = IntegrationFixtures.arm(c, plx.id)
      assert :ok = AcquisitionSessions.recover_interrupted_runs(c.effect_db)
      if n < 3, do: IntegrationFixtures.make_due(c, plx.id)
    end

    {:ok, socket} =
      DeviceLive.mount(%{"encounter_id" => "encounter"}, session(), live_socket(DeviceLive))

    html = DeviceLive.render(socket.assigns) |> Safe.to_iodata() |> IO.iodata_to_binary()
    assert html =~ "Settlement parked after repeated interrupted runs (finalizing)"
    assert html =~ "Retry parked settlement"

    {:noreply, refused} =
      DeviceLive.handle_event(
        "retry-settlement",
        %{
          "acquisition_id" => plx.id,
          "mode" => "parked",
          "phase" => "finalizing",
          "freeze_id" => frozen.freeze_id,
          "frozen_digest" => String.duplicate("0", 64)
        },
        socket
      )

    assert refused.assigns.message == "Settlement retry refused"

    {:noreply, rearmed} =
      DeviceLive.handle_event(
        "retry-settlement",
        %{
          "acquisition_id" => plx.id,
          "mode" => "parked",
          "phase" => "finalizing",
          "freeze_id" => frozen.freeze_id,
          "frozen_digest" => frozen.digest
        },
        refused
      )

    assert rearmed.assigns.message == "Settlement retry requested"

    # Exhaust two repairable failures into verification_blocked, then rearm via DeviceAction HTTP POST.
    for attempt <- 0..1 do
      token = IntegrationFixtures.arm(c, plx.id)

      assert {:ok, :ok} =
               AcquisitionSessions.finish_settlement_work(
                 c.effect_db,
                 plx.id,
                 token,
                 {:error, :manifest_capacity}
               )

      if attempt == 0, do: IntegrationFixtures.make_due(c, plx.id)
    end

    csrf_token = Plug.CSRFProtection.get_csrf_token()

    conn =
      Plug.Test.conn(:post, "/encounters/encounter/acquisitions/#{plx.id}/action", %{
        "action" => "retry_settlement",
        "mode" => "verification_blocked",
        "frozen_digest" => frozen.digest
      })
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("x-csrf-token", csrf_token)
      |> Plug.Test.init_test_session(
        Map.put(session(), "_csrf_token", Plug.CSRFProtection.dump_state())
      )

    conn =
      Enum.reduce(proxy_headers("clinician"), conn, fn {k, v}, cur ->
        Plug.Conn.put_req_header(cur, k, v)
      end)

    resp = Endpoint.call(conn, [])
    assert resp.status == 200
    assert {:ok, _} = IntegrationFixtures.run_finalization(c, plx.id)
  end

  test "real LiveView callbacks, proxy membership and PubSub refresh use the ordinary pool despite urgent/effect pressure",
       %{
         context: c
       } do
    with_saturated_other_lanes(c, fn ->
      {_sockets, events} =
        traced([], fn ->
          # Actual connected mount callbacks with the pinned Socket structure and
          # proxy connect_info. HTML hydration remains a separate browser gate.
          {:ok, devices} =
            DeviceLive.mount(%{"encounter_id" => "encounter"}, session(), live_socket(DeviceLive))

          assert "gateway" in devices.assigns.devices
          assert Enum.any?(devices.assigns.rows, &(&1.profile == "paired_exam"))
          assert_receive :refresh, 1_500
          {:noreply, devices} = DeviceLive.handle_info(:refresh, devices)
          assert devices.redirected == nil

          {:ok, exam} =
            ExamLive.mount(%{"encounter_id" => "encounter"}, session(), live_socket(ExamLive))

          assert length(exam.assigns.records) == 1 and exam.assigns.error == nil
          :ok = Exam.announce("encounter", c)
          assert_receive :exam_changed
          {:noreply, exam} = ExamLive.handle_info(:exam_changed, exam)
          assert length(exam.assigns.records) == 1 and exam.assigns.error == nil
          :ok = Phoenix.PubSub.unsubscribe(Exam.PubSub, "exam:encounter")
          conn = proxy_request()
          assert conn.status == 200 and JSON.decode!(conn.resp_body)["iceServers"] == []
          # Default membership must not consult lab/runtime configuration at all.
          lab = Application.fetch_env!(:mf_exam, :lab)
          Application.delete_env(:mf_exam, :lab)

          try do
            assert Exam.member?("encounter", "clinician", :clinician)
            refute Exam.member?("encounter", "patient", :clinician)
          after
            Application.put_env(:mf_exam, :lab, lab)
          end

          {devices, exam}
        end)

      assert_read_trace(events, "live_mount_pubsub_proxy_default_member", c)
      assert_called(events, DeviceSessions, :list)
      assert_called(events, Records, :list)
      members = calls(events, Records, :member?)
      assert Enum.any?(members, fn [_, _, _, _, access] -> access == :read end)
      assert Enum.any?(members, fn [_, _, _, _, access] -> access == :mutate end)
      assert_called(events, AcquisitionSessions, :authorize_browser!)

      assert Enum.all?(
               calls(events, AcquisitionSessions, :authorize_browser!),
               fn [_, _, _, _, _, access, _] -> access == :read end
             )
    end)

    # A clinical mutation still enters the original managed control lane.
    {result, events} =
      traced([], fn -> Exam.pulse("encounter", "clinician", "pulse_77", 77, c) end)

    assert {:ok, _} = result

    assert Enum.any?(
             calls(events, Postgres, :write),
             fn [db, _, _] -> match?(%Postgres{lane: :ordinary, pool: Exam.Database}, db) end
           )
  end

  test "actual Talkback join renewal peer signaling and revocation retain read routing", %{
    context: c
  } do
    with_saturated_other_lanes(c, fn ->
      {{clinician, patient}, events} =
        traced([], fn ->
          clinician = join_call(:clinician, "clinician-call")
          patient = join_call(:patient, "patient-call")
          ref = push(clinician, "renew", %{"call_id" => "clinician-call", "nonce" => "renew-one"})
          assert_reply(ref, :ok, %{purpose: "talkback", remaining_ms: remaining}, 3_000)
          assert remaining > 0
          ref = push(clinician, "signal", signal("clinician-call", "patient-call"))
          assert_reply(ref, :ok, %{}, 3_000)
          {clinician, patient}
        end)

      assert_read_trace(events, "talkback_join_renew_peer_signal", c)
      assert length(calls(events, Encounters, :authority_remaining)) >= 5
      assert_called(events, AcquisitionSessions, :authorize_browser!)

      assert Enum.all?(
               calls(events, AcquisitionSessions, :authorize_browser!),
               fn [_, _, _, _, _, access, _] -> access == :mutate end
             )

      # Only fixture administration changes this synthetic session. Product
      # reads below must observe real SQL expiry despite saturated control.
      IntegrationFixtures.mutate(
        c.db,
        "UPDATE browser_sessions SET expires_at=clock_timestamp()-interval '1 second' WHERE id=$1",
        ["patient_session"]
      )

      clinician_down = Process.monitor(clinician.channel_pid)
      patient_down = Process.monitor(patient.channel_pid)

      {_result, denied} =
        traced([clinician.channel_pid, patient.channel_pid], fn ->
          ref = push(clinician, "signal", signal("clinician-call", "patient-call"))
          assert_receive {:DOWN, ^clinician_down, :process, _, :normal}, 3_000
          refute_reply(ref, :ok)
          :ok = Exam.announce("encounter", c)
          assert_receive {:DOWN, ^patient_down, :process, _, :normal}, 3_000
          expired = channel_socket(:patient)

          assert {:error, %{reason: "unauthorized"}} =
                   subscribe_and_join(expired, TalkbackChannel, "talkback:encounter", %{
                     "call_id" => "expired-call",
                     "nonce" => "expired-nonce",
                     "purpose" => "talkback"
                   })
        end)

      assert_read_trace(denied, "expired_peer_signal_pubsub_and_join", c)
      assert_called(denied, Encounters, :authority_remaining)
    end)
  end

  test "closed encounter reads remain visible while revoked sessions and talkback stay denied", %{
    context: c
  } do
    assert {:ok, :ok} = Encounters.close(c.db, "encounter", "clinician")

    with_saturated_other_lanes(c, fn ->
      {exam, closed} =
        traced([], fn ->
          refute Exam.member?("encounter", "clinician", :clinician)
          assert Records.member?(Context.reads(c), "encounter", "clinician", :clinician, :read)

          {:ok, exam} =
            ExamLive.mount(%{"encounter_id" => "encounter"}, session(), live_socket(ExamLive))

          assert length(exam.assigns.records) == 1

          {:ok, devices} =
            DeviceLive.mount(%{"encounter_id" => "encounter"}, session(), live_socket(DeviceLive))

          assert "gateway" in devices.assigns.devices
          assert proxy_request().status == 200
          denied = channel_socket(:clinician)

          assert {:error, %{reason: "unauthorized"}} =
                   subscribe_and_join(denied, TalkbackChannel, "talkback:encounter", %{
                     "call_id" => "closed-call",
                     "nonce" => "closed-nonce",
                     "purpose" => "talkback"
                   })

          exam
        end)

      assert_read_trace(closed, "closed_encounter_access_arguments", c)

      IntegrationFixtures.mutate(
        c.db,
        "UPDATE browser_sessions SET revoked=true WHERE id=$1",
        ["clinician_session"]
      )

      {_result, revoked} =
        traced([], fn ->
          {:noreply, cleared} = ExamLive.handle_info(:exam_changed, exam)

          assert cleared.assigns.records == [] and
                   cleared.assigns.error == "Session authority ended"

          {:ok, denied} =
            DeviceLive.mount(%{"encounter_id" => "encounter"}, session(), live_socket(DeviceLive))

          assert match?({:redirect, %{to: "/"}}, denied.redirected)

          token =
            Phoenix.Token.sign(
              Endpoint,
              "exam-talkback",
              {"encounter", "clinician", :clinician, "clinician_session", "talkback"}
            )

          assert :error =
                   UserSocket.connect(%{"token" => token}, channel_socket(:clinician), %{
                     x_headers: proxy_headers("clinician")
                   })
        end)

      assert_read_trace(revoked, "revoked_live_and_socket_authority", c)
    end)
  end

  defp with_saturated_other_lanes(c, run) do
    IntegrationFixtures.with_held_connections([{c.urgent_db, 2}, {c.effect_db, 8}], run)
  end

  defp traced(pids, run) do
    collector = spawn_link(fn -> collect([]) end)
    targets = [self() | pids]
    for mfa <- @trace_mfas, do: :erlang.trace_pattern(mfa, true, [:local])
    # Phoenix may start a channel through an existing supervisor rather than
    # the requesting process. Trace newly created owners in this isolated test
    # VM too, so join's real SQL calls cannot escape the observation window.
    :erlang.trace(:new, true, [:call, {:tracer, collector}])
    for pid <- targets, do: :erlang.trace(pid, true, [:call, :set_on_spawn, {:tracer, collector}])

    try do
      result = run.()
      delivered = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^delivered}, 3_000
      token = make_ref()
      send(collector, {:snapshot, self(), token})
      assert_receive {:trace_events, ^token, events}, 3_000
      {result, events}
    after
      :erlang.trace(:new, false, [:call])

      for pid <- targets do
        if Process.alive?(pid), do: :erlang.trace(pid, false, [:call, :set_on_spawn])
      end

      for mfa <- @trace_mfas, do: :erlang.trace_pattern(mfa, false, [:local])
      send(collector, :stop)
    end
  end

  defp collect(events) do
    receive do
      {:trace, pid, :call, {module, function, args}} ->
        collect([{pid, module, function, args} | events])

      {:snapshot, owner, token} ->
        send(owner, {:trace_events, token, Enum.reverse(events)})
        collect(events)

      :stop ->
        :ok
    end
  end

  defp calls(events, module, function),
    do: for({_, ^module, ^function, args} <- events, do: args)

  defp assert_called(events, module, function),
    do:
      assert(
        calls(events, module, function) != [],
        "unobserved entry point #{inspect(module)}.#{function}"
      )

  defp assert_read_trace(events, phase, c) do
    managed = calls(events, Postgres, :read) ++ calls(events, Postgres, :write)

    for [db, _, _] <- managed,
        do: assert(match?(%Postgres{pool: Exam.Database, lane: :ordinary}, db))

    checkouts = calls(events, Postgrex, :transaction)

    for [pool, _, _] <- checkouts,
        do: assert(pool == Exam.Database or pool == Postgres.pool(c.db))

    direct =
      for [pool, _, _, _] <- calls(events, Postgrex, :query!),
          not is_struct(pool, DBConnection),
          do: pool

    for pool <- direct,
        do: assert(pool == Exam.Database or pool == Postgres.pool(c.db))

    assert managed != [] or direct != [], "no real SQL route was traced"

    IO.puts(
      "READ_LANE_CONSUMERS " <>
        JSON.encode!(%{
          phase: phase,
          managed_read_transactions: length(managed),
          ordinary_checkouts: length(checkouts),
          direct_ordinary_queries: length(direct),
          held_urgent_connections: 2,
          held_effect_connections: 8,
          trace_classification: "actual_unmodified_callbacks_and_channel_processes"
        })
    )
  end

  defp join_call(role, call) do
    actor = Atom.to_string(role)
    session = actor <> "_session"

    token =
      Phoenix.Token.sign(
        Endpoint,
        "exam-talkback",
        {"encounter", actor, role, session, "talkback"}
      )

    assert {:ok, socket} =
             UserSocket.connect(%{"token" => token}, channel_socket(role), %{
               x_headers: proxy_headers(actor)
             })

    assert {:ok, %{purpose: "talkback", remaining_ms: remaining}, socket} =
             subscribe_and_join(socket, TalkbackChannel, "talkback:encounter", %{
               "call_id" => call,
               "nonce" => call <> "-nonce",
               "purpose" => "talkback"
             })

    assert remaining > 0
    socket
  end

  defp channel_socket(role),
    do:
      socket(UserSocket, "a06-#{role}", %{
        encounter_id: "encounter",
        actor: Atom.to_string(role),
        role: role,
        session: "#{role}_session"
      })

  defp signal(call, target),
    do: %{
      "type" => "offer",
      "id" => call,
      "target" => target,
      "offer" => "synthetic-offer",
      "sdp" => "synthetic-cooperative-signaling-only"
    }

  defp session,
    do: %{
      "lab_encounter" => "encounter",
      "exam_actor" => "clinician",
      "exam_role" => "clinician",
      "exam_session" => "clinician_session"
    }

  defp live_socket(view),
    do: %Phoenix.LiveView.Socket{
      endpoint: Endpoint,
      view: view,
      transport_pid: self(),
      assigns: %{__changed__: %{}, flash: %{}},
      private: %{live_temp: %{}, connect_info: %{x_headers: proxy_headers("clinician")}}
    }

  defp proxy_headers(actor), do: [{"x-exam-proxy-token", @proxy_secret}, {"x-exam-actor", actor}]

  defp proxy_request do
    conn =
      Plug.Test.conn(:get, "/encounters/encounter/ice") |> Plug.Test.init_test_session(session())

    conn =
      Enum.reduce(proxy_headers("clinician"), conn, fn {key, value}, current ->
        Plug.Conn.put_req_header(current, key, value)
      end)

    Endpoint.call(conn, [])
  end

  defp restore_env(key, nil), do: Application.delete_env(:mf_exam, key)
  defp restore_env(key, value), do: Application.put_env(:mf_exam, key, value)
end
