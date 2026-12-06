defmodule MedFabric.Exam.Context do
  @moduledoc "Explicit host composition and separate SQL admission lanes."
  alias MedFabric.Store.Postgres

  @enforce_keys [:db, :artifact_dir, :root_owner, :registry, :writers, :pubsub]
  defstruct @enforce_keys ++
              [
                urgent_db: nil,
                effect_db: nil,
                finalizer: MedFabric.Exam.AcquisitionFinalizer,
                settlement_tasks: MedFabric.Exam.SettlementTasks,
                verification_workers: 1
              ]

  def effects(%{effect_db: %Postgres{lane: :effects} = db}), do: db
  def effects(%{db: %Postgres{lane: :bootstrap} = db}), do: db
  def urgent(%{urgent_db: %Postgres{lane: :urgent} = db}), do: db
  def urgent(%{db: %Postgres{lane: :bootstrap} = db}), do: db
  def reads(%{db: %Postgres{lane: lane} = db}) when lane in [:ordinary, :bootstrap], do: db
end
