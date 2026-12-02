defmodule MedFabric.Exam.Context do
  @moduledoc "Explicit host composition. Reusable Domain, Store and Interop never select a global database."
  alias MedFabric.Store.Postgres

  @enforce_keys [:db, :artifact_dir, :root_owner, :registry, :writers, :pubsub]
  defstruct @enforce_keys ++
              [
                effect_db: nil,
                finalizer: MedFabric.Exam.AcquisitionFinalizer,
                verification_workers: 2
              ]

  def effects(%{effect_db: nil, db: db}), do: db
  def effects(%{effect_db: db}), do: db

  @doc "Observational authorization and read models share the existing nonqueueing effect pool, with the short transaction budget rather than a control permit."
  def reads(%{effect_db: %Postgres{lane: :effect} = db}), do: %{db | lane: :read}
  def reads(context), do: effects(context)
end
