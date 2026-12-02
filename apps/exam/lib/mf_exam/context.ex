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

  def effects(%{
        db: %Postgres{lane: :control, pool: control},
        effect_db: %Postgres{lane: :effect, admission: nil, pool: effect} = db
      })
      when effect != control, do: db

  def effects(%{db: %Postgres{}}),
    do: raise(ArgumentError, "managed context requires an explicit effect pool")

  def effects(%{effect_db: nil, db: db}), do: db
  def effects(%{effect_db: db}), do: db

  @doc "Read authorization uses the explicit effect pool with a short budget and no control permit."
  def reads(context) do
    case effects(context) do
      %Postgres{lane: :effect, admission: nil} = db -> %{db | lane: :read}
      %Postgres{} -> raise ArgumentError, "invalid managed effect pool"
      db -> db
    end
  end
end
