defmodule MedFabric.Exam.ChunkReclamationWorker do
  @moduledoc "Independent bounded root maintenance and read-only post-readiness scrub, never part of authority expiry or readiness."
  use GenServer
  alias MedFabric.Exam.{AcquisitionRecovery, DeviceRootLock, LogPrivacy}

  def start_link(context), do: GenServer.start_link(__MODULE__, context)

  def init(context) do
    Process.send_after(self(), :reclaim, 15_000)
    {:ok, %{context: context, scrub_cursor: "", scrub_complete?: true}}
  end

  def handle_info(:reclaim, state) do
    case DeviceRootLock.maintain(state.context) do
      :ok ->
        :ok

      {:error, :maintenance_busy} ->
        :ok

      {:error, {:maintenance_refused, reason}} ->
        LogPrivacy.failure("chunk_reclamation_refused", reason)

      {:error, {:blocked_integrity, reason}} ->
        AcquisitionRecovery.inhibit_on_contradiction!(state.context, reason)

      error ->
        LogPrivacy.failure("chunk_reclamation", error)
        System.halt(1)
    end

    Process.send_after(self(), :scrub, 7_500)
    {:noreply, state}
  end

  def handle_info(:scrub, state) do
    next = step_scrub(state)
    Process.send_after(self(), :reclaim, 7_500)
    {:noreply, next}
  end

  defp step_scrub(state) do
    case AcquisitionRecovery.scrub_next(state.context, state.scrub_cursor) do
      :end ->
        if state.scrub_complete? do
          :telemetry.execute([:med_fabric, :exam, :scrub, :pass_complete], %{count: 1}, %{})
        end

        %{state | scrub_cursor: "", scrub_complete?: true}

      {:next, key, :verified} ->
        %{state | scrub_cursor: key}

      {:next, key, :ineligible} ->
        %{state | scrub_cursor: key}

      {:next, key, {:refused, _reason}} ->
        %{state | scrub_cursor: key, scrub_complete?: false}

      {:transient, _reason} ->
        %{state | scrub_complete?: false}

      {:contradiction, reason} ->
        AcquisitionRecovery.inhibit_on_contradiction!(state.context, reason)
    end
  end
end
