Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.ControlCapabilityTest do
  use ExUnit.Case, async: false
  alias MedFabric.Exam.IntegrationFixtures
  alias MedFabric.Store.Postgres
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "ordinary checkout refusal does not enter the callback or consume urgent capacity", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)

    IntegrationFixtures.with_held_connections([{c.db, 2}], fn ->
      assert {:error, {:not_submitted, :unavailable}} =
               Postgres.write(c.db, fn _ -> flunk("callback admitted without checkout") end)

      assert {:ok, [[42]]} =
               Postgres.write(c.urgent_db, fn tx ->
                 Postgrex.query!(tx, "SELECT 42", []).rows
               end)
    end)

    assert {:ok, [[1]]} =
             Postgres.read(c.db, fn tx -> Postgrex.query!(tx, "SELECT 1", []).rows end)
  end

  test "real transaction returns committed result; read lane rejects DML", %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)

    assert {:ok, [[42]]} =
             Postgres.write(c.db, fn tx ->
               Postgrex.query!(tx, "CREATE TABLE fixture_authority_probe (value integer)", [])

               Postgrex.query!(
                 tx,
                 "INSERT INTO fixture_authority_probe VALUES (42) RETURNING value",
                 []
               ).rows
             end)

    assert {:error, {:rollback, :database_error, "25006"}} =
             Postgres.read(c.db, fn tx ->
               Postgrex.query!(tx, "UPDATE fixture_authority_probe SET value=43", [])
             end)

    assert {:ok, [[42]]} =
             Postgres.read(c.db, fn tx ->
               Postgrex.query!(tx, "SELECT value FROM fixture_authority_probe", []).rows
             end)
  end

  test "dead checkout owner cannot publish a transaction result or disable urgent SQL", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    IntegrationFixtures.mutate(c.db, "CREATE TABLE fixture_authority_probe (value integer)", [])
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        result =
          Postgres.write(c.db, fn tx ->
            Postgrex.query!(tx, "INSERT INTO fixture_authority_probe VALUES (42)", [])
            send(parent, {:entered, self()})

            receive do
              :never -> :ok
            end
          end)

        send(parent, {:returned, result})
      end)

    assert_receive {:entered, ^worker}, 2_000
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2_000
    refute_received {:returned, _}

    assert {:ok, [[0]]} =
             Postgres.read(c.urgent_db, fn tx ->
               Postgrex.query!(tx, "SELECT count(*) FROM fixture_authority_probe", []).rows
             end)
  end
end
