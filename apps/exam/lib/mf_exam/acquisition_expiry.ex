defmodule MedFabric.Exam.AcquisitionExpiry do
  @moduledoc "Closes admission before independently quiescing and settling actual source effects."
  use GenServer
  alias MedFabric.Exam.{AcquisitionIngress, AcquisitionManifest, DeviceRootLock, LogPrivacy}
  alias MedFabric.Store.AcquisitionSessions, as: S
  def start_link(context), do: GenServer.start_link(__MODULE__, context)
  def init(context), do: {:ok, context, {:continue, :start}}

  def handle_continue(:start, context) do
    Process.send_after(self(), :sweep, 2_000)
    {:noreply, context}
  end

  def handle_info(:sweep, context) do
    case expiring(context) do
      {:ok, ids} ->
        Enum.each(ids, &sweep_one(context, &1))

      {:error, _} ->
        :ok
    end

    DeviceRootLock.maintain(context)
    Process.send_after(self(), :sweep, 2_000)
    {:noreply, context}
  end

  defp expiring(context) do
    :ok = S.expire_unadmitted(context.db)
    {:ok, S.expiring(context.db)}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      LogPrivacy.failure("expiry_poll", error, __STACKTRACE__)
      {:error, :database_unavailable}
  catch
    :exit, {_, {module, _, _}} = reason when module in [GenServer, DBConnection.Holder] ->
      LogPrivacy.failure("expiry_poll", reason, __STACKTRACE__)
      {:error, :database_unavailable}
  end

  def sweep_one(context, id) do
    with {:ok, {:expire, streams}} <- S.expire(context.db, id),
         :ok <- AcquisitionIngress.quiesce(context, id, streams),
         {:ok, _} <- AcquisitionManifest.settle_interrupted(context, id) do
      DeviceRootLock.unregister_latest(context.root_owner, id)

      :ok
    else
      {:ok, :current} ->
        :ok

      failure ->
        LogPrivacy.failure("expiry_settlement", failure)
        S.settlement_pending(context.db, id)
        {:error, :settlement_pending}
    end
  rescue
    error ->
      LogPrivacy.failure("expiry_settlement", error, __STACKTRACE__)
      {:error, :settlement_outcome_unknown}
  catch
    :exit, {_, {module, _, _}} = reason when module in [GenServer, DBConnection.Holder] ->
      LogPrivacy.failure("expiry_settlement", reason, __STACKTRACE__)
      {:error, :settlement_outcome_unknown}
  end
end
