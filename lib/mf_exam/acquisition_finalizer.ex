defmodule MedFabric.Exam.AcquisitionFinalizer do
  @moduledoc "Bounded root jobs reconstructed from DB phase. No durable job table or source-poll-triggered verification."
  use GenServer
  alias MedFabric.Exam.{AcquisitionManifest, LogPrivacy}
  alias MedFabric.Store.AcquisitionSessions, as: S

  def start_link(context),
    do: GenServer.start_link(__MODULE__, context, name: Map.get(context, :finalizer, __MODULE__))

  @wake_table __MODULE__.Wake
  def wake(context) do
    if pid = GenServer.whereis(Map.get(context, :finalizer, __MODULE__)) do
      if :ets.insert_new(@wake_table, {pid}), do: send(pid, :wake)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def init(context) do
    limit = Map.get(context, :verification_workers, 2)
    unless limit in 1..8, do: raise(ArgumentError, "invalid verification concurrency")
    :ets.new(@wake_table, [:named_table, :public, :set])
    {:ok, %{context: context, jobs: %{}, timer: nil, limit: limit}, {:continue, :scan}}
  end

  def handle_continue(:scan, s), do: scan(s)

  def handle_info(:wake, s) do
    :ets.delete(@wake_table, self())
    scan(s)
  end

  def handle_info(:scan, s), do: scan(%{s | timer: nil})

  def handle_info({:verification_result, pid, id, result}, s) do
    job = Enum.find_value(s.jobs, fn {_, job} -> if job.pid == pid and job.id == id, do: job end)

    if job do
      Process.cancel_timer(job.timer)
      unless job.retiring, do: verification_result(s.context.db, id, result)
    end

    {:noreply, s}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, s) do
    case s.jobs[ref] do
      nil ->
        {:noreply, s}

      job ->
        Process.cancel_timer(job.timer)

        if reason != :normal do
          LogPrivacy.failure("verification_worker_exit", reason)
          S.verification_uncertain(s.context.db, job.id, :worker_exit)
        end

        {:noreply, %{s | jobs: Map.delete(s.jobs, ref)}}
    end
  end

  def handle_info({:verification_deadline, ref}, s) do
    case s.jobs[ref] do
      nil ->
        {:noreply, s}

      job ->
        # A timeout cannot cancel a filesystem operation. Quarantine the live
        # owner and its root reservation; a late result cannot promote phase.
        LogPrivacy.failure("verification_worker", :verification_deadline)
        S.verification_uncertain(s.context.db, job.id, :verification_deadline)
        {:noreply, put_in(s.jobs[ref], %{job | retiring: true})}
    end
  end

  defp verification_result(_db, _id, {:ok, _}), do: :ok
  defp verification_result(_db, _id, {:error, :verification_busy}), do: :ok

  defp verification_result(db, id, {:error, reason})
       when reason in [:verification_resource_capacity, :root_resource_capacity],
       do: S.verification_resource_refused(db, id, reason)

  defp verification_result(db, id, {:error, :verification_cleanup_unknown}),
    do: S.verification_uncertain(db, id, :verification_cleanup_unknown)

  defp verification_result(db, id, {:error, reason} = result) do
    LogPrivacy.failure("verification_result", reason)

    transient =
      reason in [
        :manifest_capacity,
        :snapshot_capacity,
        :verification_failed,
        :verification_retry_exhausted
      ]

    if AcquisitionManifest.known_quiescent?(result),
      do: S.verification_failed(db, id, reason, transient),
      else: S.verification_uncertain(db, id, reason)
  end

  defp verification_result(db, id, _),
    do: S.verification_failed(db, id, :verification_unknown, false)

  defp scan(s) do
    ids =
      try do
        S.recovery_ids(s.context.db)
      rescue
        error ->
          LogPrivacy.failure("verification_scan", error, __STACKTRACE__)
          []
      catch
        :exit, reason ->
          LogPrivacy.failure("verification_scan", reason, __STACKTRACE__)
          []
      end

    active = Enum.map(s.jobs, fn {_, job} -> job.id end)

    s =
      Enum.reduce(Enum.take(ids -- active, max(0, s.limit - map_size(s.jobs))), s, fn id, acc ->
        coordinator = self()

        {pid, ref} =
          spawn_monitor(fn ->
            result = AcquisitionManifest.run(acc.context, id)
            send(coordinator, {:verification_result, self(), id, result})
          end)

        timer = Process.send_after(self(), {:verification_deadline, ref}, 300_000)
        %{acc | jobs: Map.put(acc.jobs, ref, %{id: id, pid: pid, timer: timer, retiring: false})}
      end)

    timer = s.timer || Process.send_after(self(), :scan, 1_000)
    {:noreply, %{s | timer: timer}}
  end
end
