defmodule MedFabric.Exam.Application do
  @moduledoc false
  use Application
  alias MedFabric.Exam

  alias MedFabric.Exam.{
    AcquisitionExpiry,
    AcquisitionRecovery,
    ClockObservations,
    DeliveryWorker,
    LogPrivacy,
    PreviewGateway
  }

  alias MedFabric.Store.{AcquisitionSessions, Encounters, Postgres}
  @asset_revision "0.6.1"
  @asset_hashes %{
    "exam.js" => "8b7e524c9977f53641aa345e421382761d4fb8e498af2b539f3260091560cfbc",
    "acquisition.js" => "df809ffbf349fcda14e87eb13f2effe33ce2867d7381abaae0e3937988290d7c",
    "acquisition_worklet.js" => "60490d56a062445d66606f9f6a4839c4b853833ed021e62d482bf86378c46f4b"
  }

  def start(_type, _args) do
    :ok = LogPrivacy.install()
    ClockObservations.initialize_host_generation()

    case Application.get_env(:mf_exam, :lab) do
      nil ->
        if Application.get_env(:mf_exam, MedFabric.ExamWeb.Endpoint, [])[:server] == true,
          do: {:error, :runtime_configuration_required},
          else:
            Supervisor.start_link(
              [{Phoenix.PubSub, name: MedFabric.Exam.PubSub}, MedFabric.ExamWeb.Endpoint],
              strategy: :one_for_one,
              name: MedFabric.Exam.Supervisor
            )

      lab ->
        children = [
          {Phoenix.PubSub, name: MedFabric.Exam.PubSub},
          {MedFabric.Exam.DeviceRootLock,
           [
             name: MedFabric.Exam.RootOwner,
             root: lab.artifact_dir,
             deployment_uuid: lab.deployment_uuid,
             runtime_required: true,
             verification_workers: Map.get(lab, :verification_workers, 1),
             memory_bytes: Map.get(lab, :capture_memory_bytes, 2_147_483_648),
             disk_bytes: Map.get(lab, :capture_disk_bytes, 17_179_869_184),
             disk_entries: Map.get(lab, :capture_disk_entries, 4_000_000)
           ]},
          {Postgres,
           url: lab.database_url,
           name: MedFabric.Exam.Database,
           pool_size: 2,
           queue_target: 50,
           queue_interval: 100},
          {Postgres,
           url: lab.database_url,
           name: MedFabric.Exam.UrgentDatabase,
           pool_size: 2,
           queue_target: 50,
           queue_interval: 100},
          {Postgres,
           url: lab.database_url,
           name: MedFabric.Exam.EffectDatabase,
           pool_size: 8,
           queue_target: 50,
           queue_interval: 100},
          %{id: :schema, start: {__MODULE__, :schema, []}},
          {Registry, keys: :unique, name: MedFabric.Exam.AcquisitionRegistry},
          {DynamicSupervisor, strategy: :one_for_one, name: MedFabric.Exam.Writers},
          %{id: :recovery, start: {__MODULE__, :recover, []}},
          %{id: :runtime, type: :supervisor, start: {__MODULE__, :runtime, []}}
        ]

        Supervisor.start_link(children,
          strategy: :rest_for_one,
          name: MedFabric.Exam.Supervisor
        )
    end
  end

  def schema do
    lab = Exam.lab()

    db = Postgres.bootstrap(MedFabric.Exam.Database)

    with :ok <- resources(),
         {:ok, :ok} <- Postgres.migrate(db, lab.deployment_uuid),
         {:ok, %{recovery_state: "current"}} <- Postgres.identity(db) do
      :ignore
    else
      {:ok, %{recovery_state: "blocked", deployment_uuid: uuid}}
      when uuid == lab.deployment_uuid ->
        System.halt(78)

      _ ->
        {:error, :startup_validation_failed}
    end
  end

  def recover do
    context = Exam.context()

    with {:ok, epoch} <- Exam.DeviceRootLock.reset_for_recovery(context.root_owner),
         :ok <- AcquisitionRecovery.startup_admission(context),
         :ok <- AcquisitionSessions.recover_interrupted_runs(context.effect_db),
         :ok <- restore_source_reservation(context),
         :ok <- open_encounters(Exam.lab().encounters),
         :ok <- Exam.DeviceRootLock.reconciled(context.root_owner, epoch) do
      :ignore
    else
      _ -> {:error, :startup_recovery_failed}
    end
  rescue
    _ -> {:error, :startup_recovery_failed}
  catch
    :exit, _ -> {:error, :startup_recovery_failed}
  end

  def runtime do
    context = Exam.context()

    with {:ok, epoch} <- Exam.DeviceRootLock.runtime_epoch(context.root_owner) do
      Supervisor.start_link(
        __MODULE__.RuntimeSupervisor,
        {context, Application.get_env(:mf_exam, :sidecar), epoch}
      )
    end
  end

  defmodule RuntimeSupervisor do
    @moduledoc false
    alias MedFabric.Exam.DeviceRootLock
    use Supervisor

    def init({context, sidecar, epoch}) do
      :ok = DeviceRootLock.bind_runtime(context.root_owner, epoch, self())
      application = MedFabric.Exam.Application

      preview =
        if is_nil(sidecar),
          do: [],
          else: [
            %{id: :preview, type: :supervisor, start: {application, :preview, [context, sidecar]}}
          ]

      Supervisor.init(
        [%{id: :background, type: :supervisor, start: {application, :background, [context]}}] ++
          preview ++ [MedFabric.ExamWeb.Endpoint],
        strategy: :one_for_one,
        max_restarts: 3,
        max_seconds: 10
      )
    end
  end

  # Capture admission is a deployment-wide reservation. No browser creation
  # alone claims it: a confirmed SQL session must exist. A second capturing
  # session is a contradiction, not an arbitrary choice on reboot.
  defp restore_source_reservation(context) do
    case Postgres.read(context.effect_db, fn tx ->
           AcquisitionSessions.rows(
             tx,
             """
             SELECT a.id,s.encounter_id,s.source_kind,s.principal,s.browser_session,s.profile,s.boot,s.generation
             FROM acquisitions a JOIN acquisition_sessions s USING(id)
             WHERE a.state='capturing' ORDER BY a.id LIMIT 2
             """,
             []
           )
         end) do
      {:ok, []} ->
        :ok

      {:ok, [[id, encounter, kind, principal, browser_session, profile, boot, generation]]} ->
        bind = %{
          id: id,
          encounter: encounter,
          source_kind: kind,
          principal: principal,
          browser_session: browser_session,
          profile: profile,
          boot: boot,
          generation: generation
        }

        with :ok <- Exam.DeviceRootLock.admit_source(context.root_owner, id, self()),
             do: Exam.DeviceRootLock.confirm_source(context.root_owner, bind)

      _ ->
        {:error, :source_reservation_conflict}
    end
  end

  def background(context \\ Exam.context(), sidecar \\ nil) do
    preview =
      if is_nil(sidecar),
        do: [],
        else: [
          %{id: :preview, type: :supervisor, start: {__MODULE__, :preview, [context, sidecar]}}
        ]

    Supervisor.start_link(
      [
        {AcquisitionExpiry, context},
        {DeliveryWorker, context},
        {MedFabric.Exam.ChunkReclamationWorker, context},
        %{
          id: :settlement,
          type: :supervisor,
          shutdown: 90_000,
          start: {__MODULE__, :settlement, [context]}
        }
      ] ++ preview,
      strategy: :one_for_one
    )
  end

  def settlement(context) do
    Supervisor.start_link(
      [
        {Task.Supervisor, name: context.settlement_tasks},
        {MedFabric.Exam.AcquisitionFinalizer, context}
      ],
      strategy: :one_for_all
    )
  end

  def preview(context, sidecar) do
    Supervisor.start_link(PreviewGateway.children(context, sidecar), strategy: :one_for_one)
  end

  @doc false
  def resources(dir \\ Application.app_dir(:mf_exam, "priv/static")) do
    verified =
      to_string(Application.spec(:mf_exam, :vsn)) == @asset_revision and
        Enum.all?(@asset_hashes, fn {name, expected} ->
          path = Path.join(dir, name)

          with {:ok, %{type: :regular, size: size}} <- File.lstat(path),
               true <- size in 1..262_144,
               {:ok, bytes} <- File.read(path),
               true <- byte_size(bytes) == size do
            MedEx.Serialization.sha256(bytes) == expected
          else
            _ -> false
          end
        end)

    if verified, do: :ok, else: {:error, :installed_assets_mismatch}
  end

  defp open_encounters(entries),
    do:
      Enum.reduce_while(entries, :ok, fn {_id, entry}, :ok ->
        case Encounters.open(Exam.context().db, entry) do
          {:ok, :ok} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
end
