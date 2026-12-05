Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.PreviewIsolationTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false

  alias MedEx.Wire.FrameV1

  alias MedFabric.Exam.{
    AcquisitionIngress,
    AcquisitionWorkflow,
    Context,
    IntegrationFixtures,
    PreviewGateway
  }

  alias MedFabric.ExamWeb.AcquisitionSocket
  alias MedFabric.Store.{AcquisitionSessions, DeviceCommands, Encounters, Postgres}

  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "absent and restarted disposable preview cannot stop the common authoritative writer", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)
    assert {:error, :preview_disabled} = PreviewGateway.register(c, bind, spec, self())
    {:ok, owner, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
    {:ok, _} = AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame()})
    assert {:ok, %{receipt: %{durable_sample: 2}}} = AcquisitionIngress.call(owner, :checkpoint)

    start_preview(c)
    gateway = Process.whereis(PreviewGateway)
    assert {:ok, token} = PreviewGateway.register(c, bind, spec, owner)
    assert :ok = PreviewGateway.feed(token, monitor_frame())

    ref = Process.monitor(gateway)
    Process.exit(gateway, :kill)
    assert_receive {:DOWN, ^ref, :process, ^gateway, :killed}
    assert Process.alive?(owner)
    {:ok, _} = AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame(1, 2)})
    assert {:ok, %{receipt: %{durable_sample: 4}}} = AcquisitionIngress.call(owner, :checkpoint)
  end

  test "latest monitor slots stay finite under concurrent producers and failed sidecar requests",
       %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)

    start_preview(c)
    raw = monitor_frame()

    tokens =
      for n <- 1..64 do
        source = if n == 1, do: bind, else: %{bind | id: "feed_#{n}"}
        assert {:ok, token} = PreviewGateway.register(c, source, spec, self())
        token
      end

    assert {:error, :preview_capacity} =
             PreviewGateway.register(c, %{bind | id: "overflow"}, spec, self())

    tokens
    |> Task.async_stream(fn token ->
      for _ <- 1..4, do: :ok = PreviewGateway.feed(token, raw)
      :ok
    end)
    |> Enum.each(fn result -> assert result == {:ok, :ok} end)

    assert :ets.info(PreviewGateway.Slots, :size) == 64
    assert Enum.count(:ets.tab2list(PreviewGateway.Slots), &(elem(&1, 7) != nil)) in 0..64
  end

  test "viewing capability lifetime is capped by both source and current viewer session", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    {:ok, :ok} = Encounters.browser_session(c.db, "viewer", "encounter", "clinician", :clinician)

    AcquisitionSessions.rows(
      c.db,
      "UPDATE browser_sessions SET expires_at=clock_timestamp()+interval '2 seconds' WHERE id='viewer'",
      []
    )

    assert {:ok, snapshot} =
             AcquisitionSessions.preview_authority(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               "viewer"
             )

    assert snapshot.preview_remaining_ms in 1..2000

    [body, _signature] =
      String.split(
        PreviewGateway.capability(
          %{secret: String.duplicate("s", 32)},
          snapshot,
          "clinician",
          "viewer"
        ),
        "."
      )

    {:ok, bytes} = Base.url_decode64(body, padding: false)
    {:ok, claims} = MedEx.CanonicalJSON.decode(bytes, MedEx.CanonicalJSON.limits(2048, 25))

    assert String.to_integer(claims["expires_at_ms"]) - String.to_integer(claims["issued_at_ms"]) ==
             snapshot.preview_remaining_ms

    assert claims["viewer_session"] == "viewer" and
             claims["descriptor_ref"] == snapshot.descriptors["audio"]["descriptor_ref"]

    AcquisitionSessions.rows(
      c.db,
      "UPDATE acquisition_sessions SET expires_at=clock_timestamp()+interval '1 second' WHERE id=$1",
      [bind.id]
    )

    assert {:ok, shorter} =
             AcquisitionSessions.preview_authority(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               "viewer"
             )

    assert shorter.preview_remaining_ms in 1..1000

    AcquisitionSessions.rows(
      c.db,
      "UPDATE browser_sessions SET revoked=true WHERE id='viewer'",
      []
    )

    assert {:error, :session_expired} =
             AcquisitionSessions.preview_authority(
               c.db,
               "encounter",
               bind.id,
               "clinician",
               "viewer"
             )
  end

  test "overlapping browser authorization reads cannot consume heartbeat control permits", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _} = IntegrationFixtures.device(c)

    assert {:ok, :ok} =
             Encounters.browser_session(c.db, "viewer", "encounter", "clinician", :clinician)

    reads = Context.reads(c)
    assert reads.pool == c.effect_db.pool and reads.lane == :read
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          Postgres.transaction(reads, fn tx ->
            AcquisitionSessions.authorize_browser!(
              tx,
              "viewer",
              "encounter",
              "clinician",
              :clinician,
              :read,
              :share
            )

            send(parent, {:browser_read_held, self()})

            receive do
              :release -> :ok
            after
              2_000 -> flunk("read transaction was not released")
            end
          end)
        end)
      end

    try do
      for task <- tasks do
        pid = task.pid
        assert_receive {:browser_read_held, ^pid}, 2_000
      end

      assert :sys.get_state(c.root_owner).permits == %{}

      assert {:ok, %{remaining_ms: remaining}} =
               AcquisitionSessions.heartbeat(c.db, bind, "renewal")

      assert remaining in 1..30_000

      assert {:ok, %{"type" => "heartbeat_reply", "generation" => generation}} =
               DeviceCommands.poll(c.db, bind, "renewal")

      assert generation == to_string(bind.generation)
      assert {:ok, :current} = AcquisitionSessions.scoped(c.db, bind, fn _, _ -> :current end)
    after
      Enum.each(tasks, &send(&1.pid, :release))
    end

    assert Enum.map(tasks, &Task.await(&1, 5_000)) == [{:ok, :ok}, {:ok, :ok}]
  end

  test "optional observation and monitor binding preserve authority with ordinary control occupied",
       %{
         tmp_dir: root
       } do
    c = IntegrationFixtures.context(root)
    {bind, _} = IntegrationFixtures.device(c)

    assert {:ok, :ok} =
             Encounters.browser_session(c.db, "viewer", "encounter", "clinician", :clinician)

    start_preview(c)
    owner = c.root_owner
    assert {:ok, first} = GenServer.call(owner, {:control_permit, [bind.id], :ordinary})
    assert {:ok, second} = GenServer.call(owner, {:control_permit, [], :ordinary})

    try do
      assert {:error, :control_busy} = AcquisitionSessions.heartbeat(c.db, bind, "busy")
      before = :sys.get_state(owner).permits
      reads = Context.reads(c)

      assert Encounters.session_authorized?(
               reads,
               "viewer",
               "encounter",
               "clinician",
               :clinician,
               :read
             )

      refute Encounters.session_authorized?(
               reads,
               "viewer",
               "encounter",
               "patient",
               :clinician,
               :read
             )

      assert {:ok, [%{id: id}]} = AcquisitionWorkflow.list(c, "encounter", "clinician")
      assert id == bind.id

      assert {:ok, snapshot} =
               AcquisitionSessions.preview_authority(
                 reads,
                 "encounter",
                 id,
                 "clinician",
                 "viewer"
               )

      assert snapshot.generation == bind.generation and snapshot.preview_remaining_ms in 1..25_000

      wire = %{
        "schema" => "medfabric.acquisition.v3",
        "type" => "open_monitor",
        "binding" => %{
          "acquisition" => id,
          "profile" => bind.profile,
          "generation" => to_string(bind.generation),
          "connection" => bind.connection
        },
        "operation_id" => "monitor-open",
        "lease" => bind.lease,
        "acquisition" => id,
        "generation" => to_string(bind.generation)
      }

      socket = %{
        context: c,
        principal: %{kind: :device, id: bind.principal},
        kind: :monitor,
        bind: nil,
        binding: nil,
        monitor_spec: nil,
        preview_token: nil,
        operation_id: nil
      }

      assert {:push, {:text, reply}, state} =
               AcquisitionSocket.handle_in({JSON.encode!(wire), [opcode: :text]}, socket)

      assert %{"type" => "monitor_credit", "credit_frames" => 1} = JSON.decode!(reply)
      assert state.bind.generation == bind.generation and is_reference(state.preview_token)

      stale = Map.put(wire, "lease", AcquisitionSessions.nonce())

      assert {:stop, :normal, 1008, {:text, "acquisition_request_denied"}, _} =
               AcquisitionSocket.handle_in({JSON.encode!(stale), [opcode: :text]}, socket)

      assert :sys.get_state(owner).permits == before
      assert {:ok, urgent} = GenServer.call(owner, {:control_permit, [id], :urgent})
      assert :ok = GenServer.call(owner, {:control_returned, urgent})
    after
      for token <- [first, second],
          do: assert(:ok == GenServer.call(owner, {:control_returned, token}))
    end

    assert {:ok, %{remaining_ms: remaining}} =
             AcquisitionSessions.heartbeat(c.db, bind, "renewed")

    assert remaining in 1..30_000

    AcquisitionSessions.rows(
      c.db,
      "UPDATE browser_sessions SET revoked=true WHERE id='viewer'",
      []
    )

    refute Encounters.session_authorized?(
             Context.reads(c),
             "viewer",
             "encounter",
             "clinician",
             :clinician,
             :read
           )

    assert {:error, :session_expired} =
             AcquisitionSessions.preview_authority(
               Context.reads(c),
               "encounter",
               bind.id,
               "clinician",
               "viewer"
             )
  end

  defp start_preview(context) do
    config = %{url: "http://127.0.0.1:1", secret: String.duplicate("s", 32)}
    [spec] = PreviewGateway.children(context, config)
    start_supervised!(spec)
  end

  defp monitor_frame do
    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: 3,
        source_epoch: 0,
        config_epoch: :unknown,
        sequence: 0,
        first_sample: 0,
        sample_count: 960,
        payload: :binary.copy(<<0>>, 1920)
      })

    raw
  end
end
