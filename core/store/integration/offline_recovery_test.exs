defmodule MedFabric.Store.OfflineRecoveryIntegrationTest do
  # Real database-wide exclusion cannot be proved with a schema-only fixture.
  # Requires a disposable PostgreSQL cluster and a role with CREATEDB/control access.
  use ExUnit.Case, async: false
  alias MedFabric.Store.{Postgres, Recovery}
  alias MedFabric.Store.Recovery.Inventory

  @uuid "00000000-0000-4000-8000-000000000002"

  test "offline exclusion refuses a second backend and a matching inventory stays blocked" do
    url = System.fetch_env!("DATABASE_URL")
    name = "mf_offline_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    {:ok, admin} = Postgres.start_link(url: url, pool_size: 1)
    Postgrex.query!(admin, "CREATE DATABASE " <> name, [])
    target = URI.to_string(%{URI.parse(url) | path: "/" <> name})

    on_exit(fn ->
      {:ok, cleanup} = Postgres.start_link(url: url, pool_size: 1)

      try do
        Postgrex.query!(cleanup, "DROP DATABASE " <> name <> " WITH (FORCE)", [])
      after
        GenServer.stop(cleanup)
      end
    end)

    maintenance = %Postgres{pool: admin, lane: :offline}
    {:ok, pool} = Postgres.start_link(url: target, pool_size: 1)
    db = %Postgres{pool: pool, lane: :offline}
    assert {:ok, :ok} = Postgres.migrate(Postgres.bootstrap(pool), @uuid)
    assert {:ok, :ok} = Postgres.verify_existing(db, @uuid)
    assert {:error, :offline_writer_exclusion_unproved} = Recovery.block_offline(db)

    assert {:error, :maintenance_database_mismatch} = Recovery.exclude_writers(db, db)

    {:ok, peer} = Postgres.start_link(url: target, pool_size: 1)

    assert {:error, :offline_writer_exclusion_unproved} =
             Recovery.exclude_writers(db, maintenance)

    assert [[1]] = Postgrex.query!(peer, "SELECT 1", []).rows
    assert {:ok, %{recovery_state: "current"}} = Postgres.identity(db)
    :ok = GenServer.stop(peer)

    assert {:ok, :ok} = Recovery.exclude_writers(db, maintenance)

    assert [[false]] =
             Postgrex.query!(admin, "SELECT datallowconn FROM pg_database WHERE datname=$1", [
               name
             ]).rows

    assert {:ok, identity} = Recovery.block_offline(db)
    assert {:ok, ^identity} = Recovery.block_offline(db)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(db)

    assert {:error, :database_pool_not_ready} =
             Postgres.start_link(url: target, pool_size: 1, ready_timeout: 500)

    root = Path.join(System.tmp_dir!(), name)
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    path = Path.join(root, "inventory.mfri")
    assert {:ok, digest} = Inventory.write(db, path)
    assert {:ok, ^digest} = Inventory.verify(db, path)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(db)
    :ok = GenServer.stop(pool)
    :ok = GenServer.stop(admin)
  end
end
