defmodule MedFabric.Exam.Application do
  @moduledoc false
  use Application
  alias MedFabric.Exam

  alias MedFabric.Exam.{
    AcquisitionExpiry,
    AcquisitionManifest,
    ClockObservations,
    DeliveryWorker,
    LogPrivacy,
    PreviewGateway
  }

  alias MedFabric.Store.{AcquisitionSessions, Encounters, Postgres}
  @asset_revision "0.4.0"
  @asset_hashes %{
    "exam.js" => "e66a8f21dba4e6847c373c814e2a5dddf79509c440dc1245e8c6a4d9baf8aacf",
    "acquisition.js" => "a3e7947d096f465d6c006f8059101b691c7f5cd62851f2a9e077037c9ac9229e",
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
             verification_workers: Map.get(lab, :verification_workers, 2),
             memory_bytes: Map.get(lab, :capture_memory_bytes, 2_147_483_648),
             disk_bytes: Map.get(lab, :capture_disk_bytes, 17_179_869_184),
             disk_entries: Map.get(lab, :capture_disk_entries, 4_000_000)
           ]},
          {Postgres,
           url: lab.database_url,
           name: MedFabric.Exam.Database,
           pool_size: 4,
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
          MedFabric.ExamWeb.Endpoint,
          %{id: :background, type: :supervisor, start: {__MODULE__, :background, []}}
        ]

        Supervisor.start_link(children,
          strategy: :rest_for_one,
          name: MedFabric.Exam.Supervisor
        )
    end
  end

  def schema do
    lab = Exam.lab()

    with :ok <- resources(),
         {:ok, :ok} <- Postgres.migrate(MedFabric.Exam.Database, lab.deployment_uuid),
         {:ok, %{recovery_state: "current"}} <- Postgres.identity(MedFabric.Exam.Database),
         :ok <- open_encounters(lab.encounters) do
      :ignore
    else
      _ -> {:error, :startup_validation_failed}
    end
  end

  def recover do
    :ok = AcquisitionManifest.recover(Exam.context())
    :ignore
  rescue
    _ -> {:error, :startup_recovery_failed}
  catch
    :exit, _ -> {:error, :startup_recovery_failed}
  end

  def background(context \\ Exam.context(), sidecar \\ Application.get_env(:mf_exam, :sidecar)) do
    preview =
      if is_nil(sidecar), do: [], else: PreviewGateway.children(context, sidecar)

    Supervisor.start_link(
      [
        {MedFabric.Exam.AcquisitionFinalizer, context},
        {AcquisitionExpiry, context},
        {DeliveryWorker, context}
      ] ++ preview,
      strategy: :one_for_one
    )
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
            AcquisitionSessions.hash(bytes) == expected
          else
            _ -> false
          end
        end)

    if verified, do: :ok, else: {:error, :installed_assets_mismatch}
  end

  defp open_encounters(entries),
    do:
      Enum.reduce_while(entries, :ok, fn {_id, entry}, :ok ->
        case Encounters.open(MedFabric.Exam.Database, entry) do
          {:ok, :ok} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
end
