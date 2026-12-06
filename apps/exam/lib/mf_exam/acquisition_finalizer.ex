defmodule MedFabric.Exam.AcquisitionFinalizer do
  @moduledoc "Durable single-run settlement admission with supervised workers and checked retirement."
  use GenServer
  alias MedFabric.Exam.{AcquisitionManifest, Context, DeviceRootLock, LogPrivacy}
  alias MedFabric.Store.AcquisitionSessions, as: S
  @work_ms 300_000
  @retirement_ms 90_000

  def start_link(context), do: GenServer.start_link(__MODULE__, context, name: Map.get(context, :finalizer, __MODULE__))

  def init(context) do
    limit = Map.get(context,:verification_workers,2)
    unless limit in 1..8, do: raise(ArgumentError,"invalid verification concurrency")
    if S.stranded_runs?(context.db), do: System.halt(1)
    {:ok,%{context: context, jobs: %{}, limit: limit},{:continue,:scan}}
  end

  def handle_continue(:scan,s), do: scan(s)
  def handle_info(:scan,s), do: scan(s)
  def handle_info({:settlement_result,pid,id,token,result},s) do
    jobs = Map.new(s.jobs,fn {ref,job} ->
      if job.pid == pid and job.id == id and job.token == token,
        do: {ref,%{job | result: result}}, else: {ref,job}
    end)
    {:noreply,%{s | jobs: jobs}}
  end
  def handle_info({:DOWN,ref,:process,pid,reason},s) do
    case s.jobs[ref] do
      %{pid: ^pid} = job ->
        if reason != :normal, do: LogPrivacy.failure("settlement_worker_exit",reason)
        {:noreply,put_in(s.jobs[ref],%{job | down: true})}
      _ -> {:noreply,s}
    end
  end
  def handle_info(_,s), do: {:noreply,s}

  defp scan(s) do
    now = System.monotonic_time(:millisecond)
    jobs = Enum.reduce(s.jobs,%{},fn {ref,job},acc ->
      cond do
        job.down and DeviceRootLock.verification_retired?(s.context.root_owner,job.id,job.pid) ->
          if AcquisitionManifest.known_quiescent?(job.result) do
            case S.finish_settlement_work(Context.effects(s.context),job.id,job.token,job.result) do
              {:ok,:ok} -> acc
              _ -> if now >= job.retire_by, do: System.halt(1), else: Map.put(acc,ref,job)
            end
          else
            # No result or unclassified physical state: leave durable arm for cold proof.
            System.halt(1)
          end
        now >= job.retire_by -> System.halt(1)
        true -> Map.put(acc,ref,job)
      end
    end)
    s = %{s | jobs: jobs}
    active = Enum.map(jobs,fn {_,j} -> j.id end)
    free = max(0,s.limit-map_size(jobs))
    ids = if free > 0, do: S.recovery_ids(s.context.db), else: []
    s = Enum.reduce(Enum.take(ids -- active,free),s,&launch(&2,&1))
    Process.send_after(self(),:scan,1_000)
    {:noreply,s}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      LogPrivacy.failure("settlement_scan",error,__STACKTRACE__)
      Process.send_after(self(),:scan,1_000)
      {:noreply,s}
  end

  defp launch(s,id) do
    token = S.nonce()
    case S.begin_settlement_work(Context.effects(s.context),id,token) do
      {:ok,^token} ->
        coordinator = self()
        deadline = System.monotonic_time(:millisecond)+@work_ms
        case Task.Supervisor.start_child(s.context.settlement_tasks,fn ->
          # Wait until the coordinator has installed its monitor before work.
          receive do
            {:run,^token} ->
              result = AcquisitionManifest.run(s.context,id,token,deadline)
              send(coordinator,{:settlement_result,self(),id,token,result})
          after 5_000 -> exit(:settlement_launch_unconfirmed)
          end
        end) do
          {:ok,pid} ->
            ref = Process.monitor(pid)
            job = %{id: id, token: token, pid: pid, result: nil, down: false,
                    retire_by: deadline+@retirement_ms}
            send(pid,{:run,token})
            put_in(s.jobs[ref],job)
          _ -> System.halt(1)
        end
      {:error,:commit_unknown} -> System.halt(1)
      {:error,:durability_policy_violation} -> System.halt(1)
      _ -> s
    end
  end
end
