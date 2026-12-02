defmodule MedFabric.Store.PostgresAdmissionTest do
  use ExUnit.Case, async: true
  alias MedFabric.Store.Postgres

  test "a managed control lane rejects missing or malformed capabilities before checkout" do
    for admission <- [
          nil,
          :invalid,
          {fn -> :ok end, fn _ -> :ok end},
          {fn _, _ -> :ok end, fn _, _ -> :ok end}
        ] do
      db = %Postgres{pool: :no_database, lane: :control, admission: admission}

      assert {:error, :control_admission_required} =
               Postgres.transaction(db, fn _ -> flunk("checkout must not occur") end)
    end
  end

  test "admission receives sorted unique IDs in the actual transaction caller" do
    caller = self()

    acquire = fn ids, class ->
      assert self() == caller
      assert ids == ["a", "z"]
      assert class == :urgent
      send(caller, :acquired)
      {:error, :control_busy}
    end

    release = fn _ -> flunk("a refused request has no permit to release") end
    db = %Postgres{pool: :no_database, lane: :control, admission: {acquire, release}}

    assert {:error, :control_busy} =
             Postgres.transaction(db, fn _ -> flunk("checkout") end,
               acquisition_ids: ["z", "a", "z"],
               control_class: :urgent
             )

    assert_received :acquired
  end

  test "capability exits propagate without cleanup or pretending to roll back" do
    caller = self()
    acquire = fn _, _ -> exit(:admission_unknown) end
    release = fn _ -> send(caller, :released) end
    db = %Postgres{pool: :no_database, lane: :control, admission: {acquire, release}}
    assert catch_exit(Postgres.transaction(db, fn _ -> :ok end)) == :admission_unknown
    refute_received :released
  end
end
