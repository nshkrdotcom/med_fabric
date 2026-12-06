defmodule MedFabric.Exam.ChunkReclamationWorker do
  @moduledoc "Independent bounded root maintenance, never part of authority expiry or readiness."
  use GenServer
  alias MedFabric.Exam.{DeviceRootLock, LogPrivacy}

  def start_link(context), do: GenServer.start_link(__MODULE__, context)

  def init(context) do
    Process.send_after(self(), :reclaim, 15_000)
    {:ok, context}
  end

  def handle_info(:reclaim, context) do
    case DeviceRootLock.maintain(context) do
      :ok ->
        :ok

      {:error, :maintenance_busy} ->
        :ok

      {:error, {:maintenance_refused, reason}} ->
        LogPrivacy.failure("chunk_reclamation_refused", reason)

      {:error, :unaccounted_artifacts} ->
        System.halt(1)

      error ->
        LogPrivacy.failure("chunk_reclamation", error)
        System.halt(1)
    end

    Process.send_after(self(), :reclaim, 15_000)
    {:noreply, context}
  end
end
