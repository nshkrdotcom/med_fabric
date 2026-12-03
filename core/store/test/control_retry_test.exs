defmodule MedFabric.Store.ControlRetryTest do
  use ExUnit.Case, async: true
  alias MedFabric.Store.ControlRetry

  test "retry policy admits only a completed 55P03 rollback once in the original budget" do
    assert ControlRetry.retry?({:error, {:database_busy, "55P03"}}, 0, -10, -1)
    assert ControlRetry.retry?({:error, {:database_busy, :lock_not_available}}, 0, 10, 11)
    refute ControlRetry.retry?({:error, {:database_busy, :lock_not_available}}, 1, 10, 11)
    refute ControlRetry.retry?({:error, {:database_busy, :lock_not_available}}, 0, 11, 11)

    for outcome <- [
          {:error, {:database_busy, :deadlock_detected}},
          {:error, {:database_busy, :query_canceled}},
          {:error, :outcome_unknown},
          {:error, :disconnected},
          {:error, :timeout},
          {:ok, :renewed}
        ] do
      refute ControlRetry.retry?(outcome, 0, 10, 11)
    end
  end

  test "successful renewal followed by failed poll retries only the poll" do
    counter = :atomics.new(2, signed: false)
    deadline = System.monotonic_time(:millisecond) + 10_000

    assert {:ok, :renewed} =
             ControlRetry.run(:renewal, deadline, fn ->
               :atomics.add_get(counter, 1, 1)
               {:ok, :renewed}
             end)

    assert {:ok, :command} =
             ControlRetry.run(:poll, deadline, fn ->
               case :atomics.add_get(counter, 2, 1) do
                 1 -> {:error, {:database_busy, :lock_not_available}}
                 2 -> {:ok, :command}
               end
             end)

    assert :atomics.get(counter, 1) == 1
    assert :atomics.get(counter, 2) == 2
  end

  test "a second conclusive lock failure does not acquire a third permit" do
    counter = :atomics.new(1, signed: false)
    deadline = System.monotonic_time(:millisecond) + 10_000

    assert {:error, {:database_busy, :lock_not_available}} =
             ControlRetry.run(:poll, deadline, fn ->
               :atomics.add_get(counter, 1, 1)
               {:error, {:database_busy, :lock_not_available}}
             end)

    assert :atomics.get(counter, 1) == 2
  end

  test "lost command result has one attempt and requires command reconciliation" do
    counter = :atomics.new(1, signed: false)
    deadline = System.monotonic_time(:millisecond) + 10_000

    assert {:error, :outcome_unknown} =
             ControlRetry.run(:poll, deadline, fn ->
               :atomics.add_get(counter, 1, 1)
               {:error, :outcome_unknown}
             end)

    assert :atomics.get(counter, 1) == 1
  end

  test "expired budget runs no phase and reports its precise name" do
    deadline = System.monotonic_time(:millisecond)

    assert {:error, {:control_deadline, :renewal}} =
             ControlRetry.run(:renewal, deadline, fn -> flunk("expired renewal ran") end)

    assert {:error, {:control_deadline, :poll}} =
             ControlRetry.run(:poll, deadline, fn -> flunk("expired poll ran") end)
  end

  test "expiry during the only retry suppresses a late successful renewal" do
    counter = :atomics.new(1, signed: false)
    deadline = System.monotonic_time(:millisecond) + 1_000

    assert {:error, {:control_deadline, :renewal}} =
             ControlRetry.run(:renewal, deadline, fn ->
               case :atomics.add_get(counter, 1, 1) do
                 1 ->
                   {:error, {:database_busy, :lock_not_available}}

                 2 ->
                   # Wait on the actual original cutoff, not an arbitrary race delay.
                   receive do
                   after
                     max(0, deadline - System.monotonic_time(:millisecond)) -> {:ok, :renewed}
                   end
               end
             end)

    assert :atomics.get(counter, 1) == 2
  end
end
