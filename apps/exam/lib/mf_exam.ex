defmodule MedFabric.Exam do
  @moduledoc "Composition of common acquisition, native review and independently durable delivery."
  alias MedFabric.Domain.Review
  alias MedFabric.Exam.Context
  alias MedFabric.Store.{Deliveries, Records}
  def lab, do: Application.fetch_env!(:mf_exam, :lab)

  def context do
    lab = lab()
    owner = Process.whereis(MedFabric.Exam.RootOwner)

    %Context{
      db: %MedFabric.Store.Postgres{pool: MedFabric.Exam.Database, lane: :ordinary},
      urgent_db: %MedFabric.Store.Postgres{pool: MedFabric.Exam.UrgentDatabase, lane: :urgent},
      verification_workers: Map.get(lab, :verification_workers, 1),
      effect_db: %MedFabric.Store.Postgres{pool: MedFabric.Exam.EffectDatabase, lane: :effects},
      artifact_dir: lab.artifact_dir,
      root_owner: owner,
      registry: MedFabric.Exam.AcquisitionRegistry,
      writers: MedFabric.Exam.Writers,
      pubsub: MedFabric.Exam.PubSub
    }
  end

  def member?(
        enc,
        actor,
        role,
        db \\ %MedFabric.Store.Postgres{pool: MedFabric.Exam.Database, lane: :ordinary}
      )

  def member?(enc, actor, role, db) when role in [:patient, "patient"],
    do: Records.member?(db, enc, actor, :patient)

  def member?(enc, actor, role, db) when role in [:clinician, "clinician"],
    do: Records.member?(db, enc, actor, :clinician)

  def member?(_, _, _, _), do: false

  def announce(enc, context \\ context()),
    do: Phoenix.PubSub.broadcast(context.pubsub, "exam:" <> enc, :exam_changed)

  def pulse(enc, actor, request_id, value, context \\ context()) do
    with {:ok, id} <- Records.put_pulse(context.db, enc, actor, request_id, value) do
      announce(enc, context)
      {:ok, id}
    end
  end

  def accept(enc, id, actor, request_id, context \\ context()) do
    with {:ok, source} <- Records.manual(context.db, enc, id, actor),
         {:ok, plan} <-
           Review.plan(
             source,
             actor,
             request_id,
             %{"decision" => "accept", "note" => ""},
             DateTime.utc_now()
           ),
         {:ok, outcome} <- Records.accept_plan(context.db, plan) do
      announce(enc, context)
      {:ok, outcome}
    end
  end

  def deliver(enc, id, actor, context \\ context()) do
    with {:ok, :ok} <- Deliveries.authorize(context.db, id, enc, actor),
         {:ok, intent} <- Deliveries.get(context.db, id) do
      if intent.status in ["blocked", "retryable", "unresolved"],
        do: Deliveries.remediate(context.db, id, actor),
        else: {:ok, intent.status}
    end
  end

  @doc "Resolve one delivery attempt with qualified, signed destination audit evidence."
  def settle_delivery(enc, id, attempt_id, actor, evidence, context \\ context()) do
    with {:ok, :ok} <- Deliveries.authorize(context.db, id, enc, actor),
         {:ok, status} <- Deliveries.settle_attempt(context.db, id, attempt_id, actor, evidence) do
      announce(enc, context)
      {:ok, status}
    end
  end
end
