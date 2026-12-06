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
  @asset_revision "0.6.0"
  @asset_hashes %{
    "exam.js" => "158994729948345b2d993f5dc4df4323a5faccf236cd67cd7ba0d1546a70c8dd",
    "acquisition.js" => "cf51b5f0e81758eed8e62d7b89df6a7f8d28a7c53df4a7629545a76e01299fd6",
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
      _ -> {:error, :startup_validation_failed}
    end
  end

  def recover do
    :ok = AcquisitionRecovery.startup(Exam.context())
    :ok = AcquisitionSessions.recover_interrupted_runs(Exam.context().effect_db)
    :ok = open_encounters(Exam.lab().encounters)
    :ignore
  rescue
    _ -> {:error, :startup_recovery_failed}
  catch
    :exit, _ -> {:error, :startup_recovery_failed}
  end

  def runtime do
    context = Exam.context()
    sidecar = Application.get_env(:mf_exam, :sidecar)

    preview =
      if is_nil(sidecar),
        do: [],
        else: [
          %{id: :preview, type: :supervisor, start: {__MODULE__, :preview, [context, sidecar]}}
        ]

    Supervisor.start_link(
      [
        %{id: :background, type: :supervisor, start: {__MODULE__, :background, [context]}}
      ] ++ preview ++ [MedFabric.ExamWeb.Endpoint],
      strategy: :one_for_one
    )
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
        %{id: :settlement, type: :supervisor, shutdown: 90_000, start: {__MODULE__, :settlement, [context]}}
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
