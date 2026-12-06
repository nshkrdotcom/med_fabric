Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.ExplicitRootExpiryTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false
  alias MedFabric.Exam.{AcquisitionExpiry, DeviceRootLock, IntegrationFixtures}
  alias MedFabric.Store.AcquisitionSessions, as: S
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "SQL expiry and stale DOWN preserve unrelated local root authority", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, _, _, _} = IntegrationFixtures.browser(c)
    other_root = root <> "-default"

    {:ok, default} =
      DeviceRootLock.start_link(
        name: MedFabric.Exam.RootOwner,
        root: other_root,
        deployment_uuid: "00000000-0000-4000-8000-000000000003"
      )

    on_exit(fn -> File.rm_rf!(other_root) end)

    first =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    replacement =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    default_key = {bind.id, bind.generation, "default"}
    old_key = {bind.id, bind.generation, bind.connection}
    :ok = DeviceRootLock.register_latest(default, %{bind | connection: "default"}, self())
    :ok = DeviceRootLock.register_latest(c.root_owner, bind, first)
    old = :sys.get_state(c.root_owner).latest[old_key]

    :ok =
      DeviceRootLock.register_latest(
        c.root_owner,
        %{bind | connection: "replacement"},
        replacement
      )

    current_key = {bind.id, bind.generation, "replacement"}
    send(c.root_owner, {:DOWN, old.ref, :process, first, :normal})
    send(c.root_owner, {:latest_expire, old_key, old.token})
    assert Map.has_key?(:sys.get_state(c.root_owner).latest, current_key)
    assert [{^default_key, _, _, _}] = :ets.lookup(:mf_live_ecg, default_key)

    IntegrationFixtures.mutate(
      c.db,
      "UPDATE acquisition_sessions SET expires_at=clock_timestamp()-interval '1 second' WHERE id=$1",
      [bind.id]
    )

    assert :ok = AcquisitionExpiry.sweep_one(c, bind.id)
    assert {:ok, "settlement_pending"} = S.phase(c.db, bind.id)
    assert Map.has_key?(:sys.get_state(c.root_owner).latest, current_key)

    assert :ok = DeviceRootLock.unregister_latest(c.root_owner, bind.id)
    assert :sys.get_state(c.root_owner).latest == %{}
    assert [{^default_key, _, _, _}] = :ets.lookup(:mf_live_ecg, default_key)
    assert Map.has_key?(:sys.get_state(default).latest, default_key)
    send(first, :stop)
    send(replacement, :stop)
    GenServer.stop(default)
  end
end
