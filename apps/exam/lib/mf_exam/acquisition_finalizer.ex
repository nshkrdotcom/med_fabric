defmodule MedFabric.Exam.AcquisitionFinalizer do
  @moduledoc "Bounded root jobs reconstructed from DB phase; deadlines fence new effects, not admitted work."
  use GenServer
  alias MedFabric.Exam.{AcquisitionManifest, DeviceRootLock, LogPrivacy}
  alias MedFabric.Store.AcquisitionSessions, as: S

  @wake_table __MODULE__.Wake
  @verification_ms 300_000

  def start_link(context),
    do: GenServer.start_link(__MODULE__, context, name: Map.get(context, :finalizer, __MODULE__))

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
    # A wake never adds a second scan timer or retries retained DB work faster
    # than the existing one-second tick, even during an outage.
    if s.timer, do: {:noreply, s}, else: scan(s)
  end

  def handle_info(:scan, s), do: scan(%{s | timer: nil})

  def handle_info({:verification_result, pid, id, result}, s) do
    case Enum.find(s.jobs, fn {_, job} -> job.pid == pid and job.id == id end) do
      {ref, %{retiring: false, result: nil} = job} ->
        job = cancel_timer(%{job | result: result, needs_reconcile: true})
        {:noreply, put_in(s.jobs[ref], reconcile_phase(s.context.db, job))}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, s) do
    case s.jobs[ref] do
      %{pid: ^pid} = job ->
        result = job.result || {:error, :worker_exit}
        if reason != :normal, do: LogPrivacy.failure("verification_worker_exit", reason)

        job =
          cancel_timer(%{
            job
            | down: true,
              result: result,
              needs_reconcile: job.needs_reconcile or not job.phase_confirmed
          })

        {:noreply, put_in(s.jobs[ref], job)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:verification_deadline, ref}, s) do
    case s.jobs[ref] do
      %{timer: timer, result: nil} = job when not is_nil(timer) ->
        LogPrivacy.failure("verification_worker", :verification_deadline)

        job =
          cancel_timer(%{
            job
            | retiring: true,
              result: {:error, :verification_deadline},
              needs_reconcile: true
          })

        {:noreply, put_in(s.jobs[ref], reconcile_phase(s.context.db, job))}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  defp cancel_timer(%{timer: nil} = job), do: job

  defp cancel_timer(job) do
    Process.cancel_timer(job.timer)
    %{job | timer: nil}
  end

  defp verification_result(_db, _id, {:ok, _}), do: :ok

  defp verification_result(_db, _id, {:error, reason})
       when reason in [
              :verification_busy,
              :settlement_reservation_unconfirmed,
              :settlement_snapshot_changed
            ],
       do: :ok

  defp verification_result(db, id, {:error, :verification_deadline}),
    do: S.verification_uncertain(db, id, :verification_deadline)

  defp verification_result(db, id, {:error, reason})
       when reason in [:verification_resource_capacity, :root_resource_capacity],
       do: S.verification_resource_refused(db, id, reason)

  defp verification_result(db, id, {:error, reason} = result) do
    LogPrivacy.failure("verification_result", reason)
    transient = reason in [:manifest_capacity, :snapshot_capacity, :verification_retry_exhausted]

    if AcquisitionManifest.known_quiescent?(result),
      do: S.verification_failed(db, id, reason, transient),
      else: S.verification_uncertain(db, id, reason)
  end

  defp verification_result(db, id, _),
    do: S.verification_uncertain(db, id, :verification_unknown)

  defp reconcile_phase(db, %{needs_reconcile: true, result: result} = job) do
    confirmed =
      try do
        case verification_result(db, job.id, result) do
          :ok -> true
          {:ok, _} -> true
          _ -> false
        end
      rescue
        error ->
          LogPrivacy.failure("verification_reconcile", error)
          false
      catch
        :exit, reason ->
          LogPrivacy.failure("verification_reconcile", reason)
          false
      end

    %{job | phase_confirmed: confirmed, needs_reconcile: not confirmed}
  end

  defp reconcile_phase(_, job), do: job

  defp retired?(context, %{down: true, phase_confirmed: true} = job) do
    DeviceRootLock.verification_retired?(context.root_owner, job.id, job.pid)
  catch
    :exit, _ -> false
  end

  defp retired?(_, _), do: false

  defp scan(s) do
    # Reconcile first: freeing an entry at the limit admits another ID this tick.
    jobs =
      Enum.reduce(s.jobs, %{}, fn {ref, job}, kept ->
        job = reconcile_phase(s.context.db, job)
        if retired?(s.context, job), do: kept, else: Map.put(kept, ref, job)
      end)

    s = %{s | jobs: jobs}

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
        deadline = System.monotonic_time(:millisecond) + @verification_ms

        {pid, ref} =
          spawn_monitor(fn ->
            result = AcquisitionManifest.run(acc.context, id, deadline)
            send(coordinator, {:verification_result, self(), id, result})
          end)

        timer =
          Process.send_after(
            self(),
            {:verification_deadline, ref},
            max(0, deadline - System.monotonic_time(:millisecond))
          )

        job = %{
          id: id,
          pid: pid,
          deadline: deadline,
          timer: timer,
          retiring: false,
          result: nil,
          down: false,
          phase_confirmed: false,
          needs_reconcile: false
        }

        %{acc | jobs: Map.put(acc.jobs, ref, job)}
      end)

    {:noreply, %{s | timer: s.timer || Process.send_after(self(), :scan, 1_000)}}
  end
end
