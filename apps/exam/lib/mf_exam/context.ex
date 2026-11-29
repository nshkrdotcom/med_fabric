defmodule MedFabric.Exam.Context do
  @moduledoc "Explicit host composition. Reusable Domain, Store and Interop never select a global database."
  @enforce_keys [:db, :artifact_dir, :root_owner, :registry, :writers, :pubsub]
  defstruct @enforce_keys ++
              [
                effect_db: nil,
                finalizer: MedFabric.Exam.AcquisitionFinalizer,
                verification_workers: 2
              ]

  def effects(%{effect_db: nil, db: db}), do: db
  def effects(%{effect_db: db}), do: db
end
