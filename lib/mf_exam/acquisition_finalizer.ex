defmodule MedFabric.Exam.AcquisitionFinalizer do
  @moduledoc "Durable single-run settlement admission with supervised workers and checked retirement."
  use GenServer
  alias MedFabric.Exam.{AcquisitionManifest, Context, DeviceRootLock, LogPrivacy}
  alias MedFabric.Store.AcquisitionSessions, as: S
  @work_ms 300_000
  @retirement_ms 30_000

  def start_link(context),
    do: GenServer.start_link(__MODULE__, context, name: Map.get(context, :finalizer, __MODULE__))

  def init(context) do
    limit = Map.get(context, :verification_workers, 1)
    unless limit == 1, do: raise(ArgumentError, "invalid verification concurrency")
    {:ok, %{context: context, jobs: %{}, limit: limit, verified_clean: false}, {:continue, :scan}}
  end

  def handle_continue(:scan, s), do: scan(s)
  def handle_info(:scan, s), do: scan(s)

  def handle_info({:settlement_result, pid, id, token, result}, s) do
    jobs =
      Map.new(s.jobs, fn {ref, job} ->
        if job.pid == pid and job.id == id and job.token == token and
             is_nil(job.result) and not Map.get(job, :retired, false),
           do: {ref, %{job | result: result}},
           else: {ref, job}
      end)

    {:noreply, %{s | jobs: jobs}}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, s) do
    case s.jobs[ref] do
      %{pid: ^pid} = job ->
        if reason != :normal, do: LogPrivacy.failure("settlement_worker_exit", reason)
        {:noreply, put_in(s.jobs[ref], %{job | down: true})}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  defp scan(s) do
    s = s |> verify_clean() |> scan_verified()
    Process.send_after(self(), :scan, 1_000)
    {:noreply, s}
  end

  defp scan_verified(%{verified_clean: false} = s), do: s

  defp scan_verified(s) do
    now = System.monotonic_time(:millisecond)

    s = retire_jobs(s, now)
    jobs = s.jobs
    active = Enum.map(jobs, fn {_, j} -> j.id end)

    free =
      max(0, s.limit - Enum.count(jobs, fn {_, job} -> not Map.get(job, :retired, false) end))

    # Pending SQL finishes do not occupy the physical slot. Bound the existing
    # job map by the recovery poll page; never grow an unbounded retry queue.
    slots = min(free, 64 - map_size(jobs))
    ids = if slots > 0, do: due_ids(s, active), else: []

    Enum.reduce_while(ids, s, fn id, acc ->
      next = launch(acc, id)

      if map_size(next.jobs) > map_size(acc.jobs) or
           System.monotonic_time(:millisecond) - now >= 2_000,
         do: {:halt, next},
         else: {:cont, next}
    end)
  end

  # A full SQL-only backlog must not delay observation of the physical worker
  # by 64 sequential transaction/readback budgets. Retry one already-retired
  # record per scan in acquisition order, with wraparound. A newly retired
  # physical worker still gets its own immediate finish attempt.
  defp retire_jobs(s, now) do
    {retired, physical} =
      Enum.split_with(s.jobs, fn {_, job} -> Map.get(job, :retired, false) end)

    jobs =
      Enum.reduce(physical, s.jobs, fn {ref, job}, acc ->
        retire_job(s.context, ref, job, Map.delete(acc, ref), now)
      end)

    case next_retired(retired, Map.get(s, :retry_after)) do
      nil ->
        Map.delete(%{s | jobs: jobs}, :retry_after)

      {ref, job} ->
        jobs = retire_job(s.context, ref, job, Map.delete(jobs, ref), now)
        # A single pending record needs no rotation cursor. In particular, a
        # refused reconciliation must not change an otherwise unchanged job state.
        if length(retired) > 1,
          do: Map.put(%{s | jobs: jobs}, :retry_after, job.id),
          else: %{s | jobs: jobs}
    end
  end

  defp next_retired(retired, cursor) do
    ordered = Enum.sort_by(retired, fn {_, job} -> job.id end)

    Enum.find(ordered, fn {_, job} -> is_nil(cursor) or job.id > cursor end) ||
      List.first(ordered)
  end

  # Only the read-only poll can be retried without knowledge of a new effect.
  # In particular, never return the pre-retirement state after a failed poll.
  defp due_ids(s, active) do
    S.recovery_ids(effects_db(s.context), active)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      LogPrivacy.failure("settlement_scan", error, __STACKTRACE__)
      []
  end

  defp retire_job(context, ref, %{retired: true, result: {_, result}} = job, acc, _now),
    do: finish_retired_job(context, ref, job, result, acc)

  defp retire_job(context, ref, job, acc, now) do
    case {job.down, job.result} do
      {true, {kind, result}} when kind in [:not_started, :retired, :retirement_unconfirmed] ->
        if verification_retired?(context, job) do
          finish_retired_job(context, ref, Map.put(job, :retired, true), result, acc)
        else
          keep_job(ref, job, acc, now)
        end

      {true, _} ->
        System.halt(1)

      {false, _} ->
        keep_job(ref, job, acc, now)
    end
  end

  defp verification_retired?(context, job) do
    DeviceRootLock.verification_retired?(context.root_owner, job.id, job.pid)
  catch
    :exit, {:timeout, _} -> false
  end

  defp finish_retired_job(context, ref, job, result, acc) do
    outcome =
      if Map.get(job, :reconciling, false) do
        S.reconcile_settlement_work(Context.effects(context), job.id, job.token, result)
      else
        S.finish_settlement_work(Context.effects(context), job.id, job.token, result)
      end

    case outcome do
      {:ok, :ok} ->
        acc

      {:ok, :retired_no_claim} ->
        LogPrivacy.failure("settlement_retired_no_claim", :commit_unknown)
        acc

      {:error, :commit_unknown} ->
        Map.put(acc, ref, Map.put(job, :reconciling, true))

      {:error, {:not_submitted, _}} ->
        Map.put(acc, ref, job)

      {:error, {:rollback, kind, _}} when kind in [:contention, :cancelled] ->
        Map.put(acc, ref, job)

      _ ->
        System.halt(1)
    end
  end

  defp keep_job(ref, job, acc, now) do
    if max(now, System.monotonic_time(:millisecond)) >= job.retire_by,
      do: System.halt(1),
      else: Map.put(acc, ref, job)
  end

  defp verify_clean(%{verified_clean: true} = s), do: s

  defp verify_clean(s) do
    if S.stranded_runs?(effects_db(s.context)), do: System.halt(1)
    %{s | verified_clean: true}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      LogPrivacy.failure("settlement_startup_read", error, __STACKTRACE__)
      s
  end

  defp effects_db(%Context{} = context), do: Context.effects(context)
  defp effects_db(%{db: db}), do: db

  defp launch(s, id) do
    token = S.nonce()

    case S.begin_settlement_work(Context.effects(s.context), id, token) do
      {:ok, ^token} ->
        launch_armed(s, id, token)

      {:error, :commit_unknown} ->
        # This invocation has not called the supervisor. Never launch on an
        # uncertain arm. Reconcile the exact token without occupying a worker.
        LogPrivacy.failure("settlement_arm_unknown", :commit_unknown)
        unlaunched(s, id, token, true)

      {:error, :durability_policy_violation} ->
        System.halt(1)

      _ ->
        s
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      LogPrivacy.failure("settlement_launch_unknown", error, __STACKTRACE__)
      System.halt(1)
  catch
    :exit, reason ->
      LogPrivacy.failure("settlement_launch_unknown", reason, __STACKTRACE__)
      System.halt(1)
  end

  defp launch_armed(s, id, token) do
    coordinator = self()
    deadline = System.monotonic_time(:millisecond) + @work_ms

    case Task.Supervisor.start_child(
           s.context.settlement_tasks,
           fn ->
             # Wait until the coordinator has installed its monitor before work.
             receive do
               {:run, ^token} ->
                 result = AcquisitionManifest.run(s.context, id, token, deadline)
                 send(coordinator, {:settlement_result, self(), id, token, result})
             after
               5_000 -> exit(:settlement_launch_unconfirmed)
             end
           end,
           shutdown: 45_000
         ) do
      {:ok, pid} ->
        ref = Process.monitor(pid)

        job = %{
          id: id,
          token: token,
          pid: pid,
          result: nil,
          down: false,
          reconciling: false,
          retire_by: deadline + @retirement_ms
        }

        send(pid, {:run, token})
        put_in(s.jobs[ref], job)

      {:error, :max_children} ->
        # DynamicSupervisor's explicit capacity refusal creates no child.
        unlaunched(s, id, token, false)

      _ ->
        System.halt(1)
    end
  end

  defp unlaunched(s, id, token, reconciling) do
    job = %{
      id: id,
      token: token,
      pid: nil,
      result: {:not_started, {:error, :settlement_reservation_unconfirmed}},
      down: true,
      retired: true,
      reconciling: reconciling
    }

    put_in(s.jobs[make_ref()], job)
  end
end
