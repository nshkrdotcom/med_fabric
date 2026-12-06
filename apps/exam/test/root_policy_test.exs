defmodule MedFabric.Exam.RootPolicyTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.DeviceRootLock.{Gate, Ledger}

  test "retirement is serialized before an old owner can submit another effect" do
    owner = self()
    gate = Gate.new(owner, make_ref()) |> Map.merge(%{connection: "old", generation: 1})
    incoming = %{owner: owner, connection: "new", generation: 2}
    assert {:ok, retiring} = Gate.begin_open(gate, nil, incoming)
    assert {:error, :stream_open_busy} = Gate.begin_open(retiring, incoming, incoming)
    assert {:error, :owner_retiring} = Gate.admit(retiring, incoming, auth(owner, 1), owner, 0)

    successor = %{auth(owner, 2) | operation: :open, connection: "new", generation: 2}
    assert {:ok, admitted} = Gate.admit(retiring, incoming, successor, owner, 0)
    assert {:error, :authorization_consumed} = Gate.admit(admitted, incoming, successor, owner, 0)

    assert {:error, :authorization_consumed} =
             Gate.admit(
               admitted,
               incoming,
               %{successor | sequence: 1, token: make_ref()},
               owner,
               0
             )
  end

  test "same incarnation, wrong identity, expired cutoff and poisoned custody fail closed" do
    owner = self()
    gate = Gate.new(owner, make_ref()) |> Map.merge(%{connection: "old", generation: 1})

    assert {:error, :same_incarnation} =
             Gate.begin_open(gate, nil, %{owner: owner, connection: "old", generation: 1})

    assert {:error, :stale_connection} =
             Gate.admit(gate, nil, %{auth(owner, 1) | connection: "other"}, owner, 0)

    assert {:error, :stale_binding} =
             Gate.admit(gate, nil, %{auth(owner, 1) | generation: 2}, owner, 0)

    assert {:error, :admission_expired} = Gate.admit(gate, nil, auth(owner, 1), owner, 10)

    assert {:ok, dead} =
             Gate.begin_open(
               gate,
               nil,
               %{owner: :replacement, connection: "new", generation: 2},
               false
             )

    assert %{poisoned: true, retiring: true} = dead
    replacement = Gate.recovered_owner(dead, owner, make_ref())
    assert replacement.last_effect_sequence == 0 and replacement.poisoned
    poisoned = Gate.poison(gate)
    assert {:error, :prior_effect_quiescence_required} = Gate.acquire(poisoned, owner)
    assert {:error, :gate_owner_required} = Gate.admit(poisoned, nil, auth(owner, 2), owner, 0)
  end

  test "stale resource snapshots request bounded remeasurement independently of capacity" do
    token = make_ref()
    assert :ok = Ledger.measurement(token, 3, token, 3)
    assert {:error, :resource_measurement_changed} = Ledger.measurement(token, 4, token, 3)
    assert {:error, :root_ownership_lost} = Ledger.measurement(token, 3, make_ref(), 3)
    assert Ledger.remeasure?({:error, :resource_measurement_changed}, 1)
    refute Ledger.remeasure?({:error, :resource_measurement_changed}, 0)
    refute Ledger.remeasure?({:error, :root_resource_capacity}, 2)
    refute Ledger.remeasure?({:error, :root_ownership_lost}, 2)
  end

  test "each writer and reader pin prevents automatic maintenance" do
    quiet = %{
      reconciled: true,
      last_maintenance: nil,
      maintenance: nil,
      unsafe_consumer: false,
      sessions: %{},
      consumers: %{},
      gates: %{},
      openings: %{},
      resources: %{},
      playbacks: %{},
      jobs: %{}
    }

    assert Ledger.maintenance_eligible?(quiet, 0)
    refute Ledger.maintenance_eligible?(%{quiet | reconciled: false}, 0)
    refute Ledger.maintenance_eligible?(%{quiet | unsafe_consumer: true}, 0)
    refute Ledger.maintenance_eligible?(%{quiet | maintenance: %{owner: self()}}, 0)
    refute Ledger.maintenance_eligible?(%{quiet | last_maintenance: 0}, 29_999)
    assert Ledger.maintenance_eligible?(%{quiet | last_maintenance: 0}, 30_000)

    for key <- [:sessions, :consumers, :gates, :openings, :resources, :playbacks, :jobs] do
      refute Ledger.maintenance_eligible?(Map.put(quiet, key, %{pin: %{}}), 0)
    end
  end

  test "reservation and verification decisions share actual retained resource accounting" do
    {:ok, quotas} = Ledger.quotas([])
    token = make_ref()

    s = %{
      token: token,
      allocation_epoch: 0,
      maintenance: nil,
      quotas: quotas,
      resources: %{},
      sessions: %{},
      jobs: %{},
      playbacks: %{},
      gates: %{}
    }

    request = %{
      id: "paired",
      fence: "fence",
      bytes: 1,
      entries: 1,
      token: token,
      epoch: 0,
      disk_bytes: 0,
      disk_entries: 0,
      purpose: :capture
    }

    assert :ok = Ledger.reservation(s, self(), request)

    assert {:error, :root_resource_capacity} =
             Ledger.reservation(s, self(), %{request | disk_bytes: quotas.bytes})

    assert {:error, :resource_measurement_changed} =
             Ledger.reservation(%{s | allocation_epoch: 1}, self(), request)

    assert :ok = Ledger.verification(s, "a", token, 0, 0, 0, false)

    assert {:error, :resource_measurement_changed} =
             Ledger.verification(s, "a", token, -1, 0, 0, false)

    assert {:error, :verification_resource_capacity} =
             Ledger.verification(s, "a", token, 0, quotas.bytes, 0, false)

    occupied = %{s | jobs: %{"a" => %{owner: self()}}}

    assert {:error, :verification_cleanup_unknown} =
             Ledger.verification(occupied, "a", token, 0, 0, 0, false)
  end

  defp auth(owner, sequence) do
    %{
      owner: owner,
      token: make_ref(),
      sequence: sequence,
      operation: :checkpoint,
      connection: "old",
      generation: 1,
      admit_by: 10
    }
  end
end
