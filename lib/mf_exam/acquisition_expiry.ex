defmodule MedFabric.Exam.AcquisitionExpiry do
  @moduledoc "Bounded SQL-only authority expiry. Physical settlement belongs to the finalizer."
  use GenServer
  alias MedFabric.Exam.{ClockObservations, Context, LogPrivacy}
  alias MedFabric.Store.AcquisitionSessions, as: S
  def start_link(context), do: GenServer.start_link(__MODULE__, context)
  def init(context), do: {:ok, context, {:continue, :start}}

  def handle_continue(:start, context) do
    Process.send_after(self(), :sweep, 2_000)
    {:noreply, context}
  end

  def handle_info(:sweep, context) do
    sweep(context)
    Process.send_after(self(), :sweep, 2_000)
    {:noreply, context}
  end

  defp sweep(context) do
    db = Context.urgent(context)
    :ok = S.expire_unadmitted(db)
    Enum.each(S.expiring(db), &sweep_one(context, &1))
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      LogPrivacy.failure("expiry_poll", error, __STACKTRACE__)
  catch
    :exit, reason -> LogPrivacy.failure("expiry_poll", reason)
  end

  def sweep_one(context, id) do
    case S.expire(Context.urgent(context), id, ClockObservations.wall_mapping()) do
      {:ok, _} ->
        :ok

      failure ->
        LogPrivacy.failure("expiry_sql", failure)
        failure
    end
  end
end
