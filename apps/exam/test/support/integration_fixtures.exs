defmodule MedFabric.Exam.IntegrationFixtures do
  import ExUnit.Callbacks
  alias MedEx.Wire.FrameV1
  alias MedFabric.Exam.AcquisitionManifest
  alias MedFabric.Exam.ClockObservations
  alias MedFabric.Store.AcquisitionSessions
  alias MedFabric.Store.DeviceSessions
  alias MedFabric.Store.Encounters
  alias MedFabric.Store.Postgres
  @uuid "00000000-0000-4000-8000-000000000002"
  def trusted_tmp(_context) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join(System.tmp_dir!(), "mf-exam-test-" <> suffix)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{tmp_dir: dir}
  end

  def context(root, root_opts \\ []) do
    url = System.fetch_env!("DATABASE_URL")
    schema = "exam_test_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    admin = start_supervised!(Supervisor.child_spec({Postgres, url: url}, id: :fixture_admin))
    Postgrex.query!(admin, "CREATE SCHEMA " <> schema, [])

    on_exit(fn ->
      {:ok, cleanup} = Postgres.start_link(url: url)
      Postgrex.query!(cleanup, "DROP SCHEMA " <> schema <> " CASCADE", [])
      GenServer.stop(cleanup)
    end)

    db =
      start_supervised!(
        Supervisor.child_spec(
          {Postgres, url: url, parameters: [search_path: schema], pool_size: 2},
          id: :fixture_database
        )
      )

    {:ok, :ok} = Postgres.migrate(Postgres.bootstrap(db, schema), @uuid)
    :ok = File.chmod(root, 0o700)

    owner =
      start_supervised!(
        {MedFabric.Exam.DeviceRootLock,
         [name: __MODULE__.Root, root: root, deployment_uuid: @uuid] ++ root_opts}
      )

    start_supervised!({Registry, keys: :unique, name: __MODULE__.Registry})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: __MODULE__.Writers})
    start_supervised!({Phoenix.PubSub, name: __MODULE__.PubSub})
    start_supervised!({Task.Supervisor, name: __MODULE__.SettlementTasks})
    ClockObservations.initialize_host_generation()

    effect_db =
      start_supervised!(
        Supervisor.child_spec(
          {Postgres, url: url, parameters: [search_path: schema], pool_size: 8},
          id: :fixture_effect_database
        )
      )

    urgent_db =
      start_supervised!(
        Supervisor.child_spec(
          {Postgres, url: url, parameters: [search_path: schema], pool_size: 2},
          id: :fixture_urgent_database
        )
      )

    policy = %{commit: :local_durable, schema: schema}

    context = %MedFabric.Exam.Context{
      db: %Postgres{pool: db, lane: :ordinary, durability_policy: policy},
      urgent_db: %Postgres{pool: urgent_db, lane: :urgent, durability_policy: policy},
      effect_db: %Postgres{pool: effect_db, lane: :effects, durability_policy: policy},
      artifact_dir: root,
      root_owner: owner,
      registry: __MODULE__.Registry,
      writers: __MODULE__.Writers,
      settlement_tasks: __MODULE__.SettlementTasks,
      pubsub: __MODULE__.PubSub
    }

    {:ok, :ok} =
      Encounters.open(context.db, %{
        "exam" => "encounter",
        "patient_actor" => "patient",
        "clinician_actor" => "clinician"
      })

    context
  end

  # Fault injection is scoped to the disposable fixture schema. Runtime reads
  # deliberately reject DML; these statements use an explicit write transaction.
  def mutate(db, sql, args) do
    {:ok, rows} = Postgres.write(db, fn tx -> AcquisitionSessions.rows(tx, sql, args) end)
    rows
  end

  # Hold actual checked-out connections, not the retired root permit mechanism.
  def with_held_connections(lanes, run) do
    parent = self()

    holders =
      for {db, count} <- lanes, _ <- 1..count do
        Task.async(fn -> hold_connection(db, parent) end)
      end

    try do
      for task <- holders do
        pid = task.pid

        receive do
          {:fixture_checkout, ^pid} -> :ok
        after
          5_000 -> raise "fixture checkout was not acquired"
        end
      end

      run.()
    after
      for task <- holders, do: send(task.pid, :release_fixture_checkout)
      for task <- holders, do: {:ok, :released} = Task.await(task, 5_000)
    end
  end

  defp hold_connection(db, parent) do
    Postgres.write(
      db,
      fn tx ->
        [[1]] = AcquisitionSessions.rows(tx, "SELECT 1", [])
        send(parent, {:fixture_checkout, self()})

        receive do
          :release_fixture_checkout -> :released
        after
          30_000 -> raise "fixture checkout not released"
        end
      end,
      timeout: 35_000
    )
  end

  def arm(context, acquisition) do
    token = AcquisitionSessions.nonce()

    {:ok, ^token} =
      AcquisitionSessions.begin_settlement_work(context.effect_db, acquisition, token)

    token
  end

  # Fixtures that intentionally begin at a frozen boundary still pass through
  # the durable arm and retire it before admitting a new run.
  def freeze_fixture(context, acquisition) do
    alias MedFabric.Store.AcquisitionSessions, as: S
    token = arm(context, acquisition)

    {:ok, frozen} =
      S.settlement(context.effect_db, acquisition, fn tx, session ->
        S.assert_run!(tx, acquisition, token)
        S.freeze(tx, session)
      end)

    {:ok, :ok} =
      S.finish_settlement_work(
        context.effect_db,
        acquisition,
        token,
        {:error, :verification_deadline}
      )

    :ok = make_due(context, acquisition)
    {:ok, frozen}
  end

  # Move the test DB clock eligibility, not the production scheduler policy.
  # A retry may only be forced after a positively retired run.
  def make_due(context, acquisition) do
    [[^acquisition]] =
      mutate(
        context.db,
        "UPDATE acquisitions SET settlement_next_due_at=clock_timestamp() " <>
          "WHERE id=$1 AND settlement_run_id IS NULL AND settlement_next_due_at IS NOT NULL RETURNING id",
        [acquisition]
      )

    :ok
  end

  def device(context, profile \\ "paired_exam", acquisition \\ "device_acquisition") do
    true = DeviceSessions.enroll(context.db, "gateway", String.duplicate("t", 48))

    {:ok, :ok} =
      DeviceSessions.authorize(
        context.db,
        "encounter",
        "gateway",
        profile,
        "Synthetic anterior site",
        "clinician"
      )

    descriptors =
      if profile == "plx_spot_check",
        do: %{},
        else:
          Map.new(["audio", "ecg"], fn name ->
            {name, MedEx.Serialization.to_map(spec(name, acquisition, "gateway", "boot"))}
          end)

    hello = %{
      "api_revision" => 3,
      "acquisition" => acquisition,
      "encounter" => "encounter",
      "boot" => "boot",
      "profile" => profile,
      "descriptors" => descriptors
    }

    {:ok, bind} = AcquisitionSessions.admit(context.db, %{kind: :device, id: "gateway"}, hello)
    {bind, hello}
  end

  def browser(context) do
    {:ok, :ok} =
      Encounters.browser_session(context.db, "patient_session", "encounter", "patient", :patient)

    {:ok, created} =
      AcquisitionSessions.create_browser(
        context.db,
        "encounter",
        "patient",
        "patient_session",
        "page",
        "creation_request"
      )

    spec = spec("audio", created.acquisition, "patient", "page", true)

    hello = %{
      "api_revision" => 3,
      "acquisition" => created.acquisition,
      "encounter" => "encounter",
      "boot" => "page",
      "profile" => "browser_microphone",
      "creation" => created.creation,
      "descriptors" => %{"audio" => MedEx.Serialization.to_map(spec)}
    }

    principal = %{kind: :browser, id: "patient", session: "patient_session"}
    {:ok, bind} = AcquisitionSessions.admit(context.db, principal, hello)
    {bind, spec, hello, principal}
  end

  def spec(name, id, source, boot, browser? \\ false) do
    spec = %MedEx.StreamSpec{
      acquisition_id: id,
      source_ref: source,
      boot_id: boot,
      stream_id: name,
      source_epoch: 0,
      descriptor_ref: "",
      modality:
        if(browser?,
          do: "medex:browser_microphone",
          else: if(name == "audio", do: "medex:diagnostic_audio", else: "medex:ecg")
        ),
      encoding: :s16le,
      sample_rate: {if(name == "audio", do: 48_000, else: 250), 1},
      channels: [%{id: name, label: name, unit: :unknown, calibration: :unknown}],
      capabilities: %{
        encodings: [:s16le],
        max_frame_samples: if(name == "audio", do: 960, else: 25),
        max_payload_bytes: if(name == "audio", do: 1920, else: 50),
        replay: if(browser?, do: :none, else: :durable_spool),
        commands: []
      }
    }

    %{spec | descriptor_ref: MedEx.Serialization.descriptor_ref(spec)}
  end

  def frame(sequence \\ 0, first \\ 0) do
    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: 0,
        config_epoch: :unknown,
        sequence: sequence,
        first_sample: first,
        sample_count: 2,
        payload: <<1::little-16, -2::little-signed-16>>
      })

    raw
  end

  def finalize(context, bind, final \\ %{}) do
    {:ok, %{phase: "settlement_pending"}} =
      AcquisitionManifest.finish(context, bind, final)

    run_finalization(context, bind.id)
  end

  def run_finalization(context, acquisition),
    do: run_finalization(context, acquisition, System.monotonic_time(:millisecond) + 300_000)

  def run_finalization(context, acquisition, deadline) do
    alias MedFabric.Store.AcquisitionSessions, as: S
    token = S.nonce()

    with {:ok, ^token} <- S.begin_settlement_work(context.effect_db, acquisition, token) do
      context
      |> run_owned_finalization(acquisition, token, deadline)
      |> finish_fixture_run(context, acquisition, token)
    end
  end

  defp run_owned_finalization(context, id, token, deadline),
    do: run_owned(fn -> AcquisitionManifest.run(context, id, token, deadline) end)

  defp finish_fixture_run({:unproved, result}, _, _, _), do: result

  defp finish_fixture_run({kind, result}, context, id, token)
       when kind in [:not_started, :retired] do
    {:ok, :ok} = AcquisitionSessions.finish_settlement_work(context.effect_db, id, token, result)
    result
  end

  # The root lock tracks filesystem consumers, which must exit normally.
  # ExUnit shuts down its test process with :shutdown.
  def run_owned(operation), do: operation |> Task.async() |> Task.await(10_000)
end
