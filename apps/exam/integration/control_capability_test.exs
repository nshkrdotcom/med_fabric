Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.ControlCapabilityTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false
  alias MedFabric.Exam.{DeviceRootLock, IntegrationFixtures}
  alias MedFabric.Store.Postgres
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "the injected capability owns its opaque nil token and receives it once", %{tmp_dir: root} do
    c = IntegrationFixtures.context(root)
    parent = self()
    acquire = fn _, _ -> {:ok, nil} end

    release = fn nil ->
      send(parent, :nil_token_returned)
      :ok
    end

    db = %{c.db | admission: {acquire, release}}

    assert {:ok, [[1]]} =
             Postgres.transaction(db, fn tx -> Postgrex.query!(tx, "SELECT 1", []).rows end)

    assert_received :nil_token_returned
    refute_received :nil_token_returned
  end

  test "real normal transaction returns its permit once without overwriting committed result", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    caller = self()

    acquire = fn ids, class ->
      assert self() == caller and ids == ["a", "z"] and class == :urgent
      result = DeviceRootLock.acquire_control(c.root_owner, ids, class)
      send(caller, {:acquire, result})
      result
    end

    release = fn token ->
      assert self() == caller
      assert :ok = DeviceRootLock.return_control(c.root_owner, token)
      send(caller, {:release, token})
      {:error, :callback_did_not_acknowledge}
    end

    db = %{c.db | admission: {acquire, release}}

    assert {:ok, [[42]]} =
             Postgres.transaction(
               db,
               fn tx -> Postgrex.query!(tx, "SELECT 42", []).rows end,
               acquisition_ids: ["z", "a", "z"],
               control_class: :urgent
             )

    assert_received {:acquire, {:ok, token}}
    assert_received {:release, ^token}
    refute_received {:release, ^token}
    assert :sys.get_state(c.root_owner).permits == %{}
  end

  test "real transaction exit never calls release and the dead caller's permit is quarantined", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        acquire = fn ids, class ->
          result = DeviceRootLock.acquire_control(c.root_owner, ids, class)
          send(parent, {:acquire, self(), result})
          result
        end

        release = fn token -> send(parent, {:forbidden_release, token}) end
        db = %{c.db | admission: {acquire, release}}

        try do
          Postgres.transaction(
            db,
            fn tx ->
              [[1]] = Postgrex.query!(tx, "SELECT 1", []).rows
              exit(:synthetic_transaction_exit)
            end,
            acquisition_ids: ["unknown"]
          )
        catch
          :exit, reason -> send(parent, {:transaction_exit, self(), reason})
        end
      end)

    assert_receive {:acquire, ^worker, {:ok, token}}
    assert_receive {:transaction_exit, ^worker, :synthetic_transaction_exit}, 3_000
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
    refute_received {:forbidden_release, ^token}

    assert {:error, :checkout_cleanup_unknown} =
             DeviceRootLock.return_control(c.root_owner, token)

    assert {:error, :control_busy} =
             DeviceRootLock.acquire_control(c.root_owner, ["unknown"], :ordinary)

    assert Map.has_key?(:sys.get_state(c.root_owner).permits, token)
  end
end
