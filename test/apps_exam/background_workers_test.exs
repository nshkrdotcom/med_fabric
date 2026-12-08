defmodule MedFabric.Exam.BackgroundWorkerLogTest do
  # Logger capture observes the VM-wide background workers.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias MedFabric.Exam.{AcquisitionFinalizer, DeliveryWorker}
  alias MedFabric.Store.Postgres

  test "only the first exact non-retired settlement result is retained" do
    ref = make_ref()
    pid = self()
    job = %{pid: pid, id: "a", token: "t", result: nil, retired: false}
    state = %{jobs: %{ref => job}}

    assert {:noreply, ^state} =
             AcquisitionFinalizer.handle_info(
               {:settlement_result, pid, "a", "other", :wrong},
               state
             )

    assert {:noreply, accepted} =
             AcquisitionFinalizer.handle_info({:settlement_result, pid, "a", "t", :first}, state)

    assert accepted.jobs[ref].result == :first

    assert {:noreply, ^accepted} =
             AcquisitionFinalizer.handle_info(
               {:settlement_result, pid, "a", "t", :late},
               accepted
             )
  end

  test "unknown delivery retirement refuses queued work and unrelated messages" do
    state = {:paused, %{db: :must_not_checkout}}
    assert {:noreply, ^state} = DeliveryWorker.handle_info(:work, state)
    assert {:noreply, ^state} = DeliveryWorker.handle_info(:stale_message, state)
    refute_receive :work, 300
  end

  test "due-query failure is handled by the real worker without a crash report or busy loop" do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    db = %Postgres{pool: dead, lane: :ordinary}

    log =
      capture_log(fn ->
        worker = start_supervised!({DeliveryWorker, %{db: db}})

        :erlang.trace(worker, true, [:receive])

        try do
          assert_receive {:trace, ^worker, :receive, :work}, 2_000
          assert :sys.get_state(worker) == %{db: db}
          {:message_queue_len, size} = Process.info(worker, :message_queue_len)
          assert size <= 1
        after
          :erlang.trace(worker, false, [:receive])
        end
      end)

    assert log =~ "delivery_poll_failed"
    refute log =~ "crasher"
    refute log =~ "Last message"
  end
end

defmodule MedFabric.Exam.BackgroundWorkersTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.{AcquisitionExpiry, AcquisitionFinalizer, DeliveryWorker}
  alias MedFabric.Store.Postgres

  test "finalization, delivery and expiry are isolated siblings" do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}
    db = %Postgres{pool: dead, lane: :ordinary}
    tasks_name = :"settlement_tasks_#{System.unique_integer([:positive])}"

    supervisor =
      start_supervised!(%{
        id: :background,
        start:
          {MedFabric.Exam.Application, :background,
           [
             %{
               db: db,
               urgent_db: %Postgres{pool: dead, lane: :urgent},
               effects_db: %Postgres{pool: dead, lane: :effects},
               root_owner: dead,
               finalizer: nil,
               settlement_tasks: tasks_name
             }
           ]},
        type: :supervisor
      })

    children = Map.new(Supervisor.which_children(supervisor), fn {id, pid, _, _} -> {id, pid} end)
    settlement = children[:settlement]
    assert is_pid(settlement)

    settlement_children =
      Map.new(Supervisor.which_children(settlement), fn {id, pid, _, _} -> {id, pid} end)

    finalizer = settlement_children[AcquisitionFinalizer]
    assert is_pid(finalizer)
    expiry = children[AcquisitionExpiry]
    delivery = children[DeliveryWorker]
    monitor = Process.monitor(delivery)
    :erlang.trace(supervisor, true, [:procs])

    try do
      Process.exit(delivery, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^delivery, :killed}
      assert_receive {:trace, ^supervisor, :spawn, replacement, _}, 2_000

      assert {DeliveryWorker, ^replacement, _, _} =
               List.keyfind(Supervisor.which_children(supervisor), DeliveryWorker, 0)

      assert replacement != delivery
      assert Process.alive?(expiry)
      assert Process.alive?(finalizer)
    after
      :erlang.trace(supervisor, false, [:procs])
    end
  end

  test "independent finalizers own their scan cadence without shared mutable state" do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _}

    context = %{
      db: %Postgres{pool: dead, lane: :ordinary},
      finalizer: nil,
      verification_workers: 1
    }

    first = start_supervised!(Supervisor.child_spec({AcquisitionFinalizer, context}, id: :first))

    second =
      start_supervised!(Supervisor.child_spec({AcquisitionFinalizer, context}, id: :second))

    first_state = :sys.get_state(first)
    second_state = :sys.get_state(second)

    assert first_state.context == context
    assert second_state.context == context
    assert first_state.jobs == %{} and second_state.jobs == %{}
    refute first_state.verified_clean
    refute second_state.verified_clean

    for worker <- [first, second], do: :erlang.trace(worker, true, [:receive])

    try do
      assert_receive {:trace, ^first, :receive, :scan}, 2_000
      assert_receive {:trace, ^second, :receive, :scan}, 2_000
      assert :sys.get_state(first).jobs == %{}
      assert :sys.get_state(second).jobs == %{}
    after
      for worker <- [first, second], do: :erlang.trace(worker, false, [:receive])
    end
  end
end
