defmodule MedFabric.Exam.OfflineInventoryIntegrationTest do
  # Requires a disposable cluster with CREATEDB, not a schema-only fixture.
  use ExUnit.Case, async: false
  alias MedFabric.Exam.{AcquisitionRecovery, Context, DeviceRootLock}
  alias MedFabric.Exam.IntegrationFixtures, as: F
  alias MedFabric.Store.{Postgres, Recovery}

  @uuid "00000000-0000-4000-8000-000000000002"

  setup context do
    %{tmp_dir: base} = F.trusted_tmp(context)
    url = System.fetch_env!("DATABASE_URL")
    name = "mf_exam_offline_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    admin = start_supervised!({Postgres, url: url, pool_size: 1}, id: :offline_admin)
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

    pool = start_supervised!({Postgres, url: target, pool_size: 1}, id: :offline_target)
    assert {:ok, :ok} = Postgres.migrate(Postgres.bootstrap(pool), @uuid)
    root = Path.join(base, "artifacts")

    owner =
      start_supervised!(
        {DeviceRootLock, name: __MODULE__.Root, root: root, deployment_uuid: @uuid}
      )

    c = %Context{
      db: %Postgres{pool: pool, lane: :offline},
      root_owner: owner,
      artifact_dir: root,
      registry: nil,
      writers: nil,
      pubsub: nil
    }

    %{
      c: c,
      maintenance: %Postgres{pool: admin, lane: :offline},
      name: name,
      target: target,
      path: Path.join(base, "cut.mfri")
    }
  end

  test "one target connection blocks, writes and independently verifies the cut", f do
    assert {:error, :untrusted_inventory_path} =
             AcquisitionRecovery.block_inventory(
               f.c,
               f.maintenance,
               Path.join(f.c.artifact_dir, "cut")
             )

    assert [[true]] = admission(f)
    assert {:ok, %{recovery_state: "current"}} = Postgres.identity(f.c.db)

    assert {:ok, %{identity: identity, semantic_inventory_sha256: digest}} =
             AcquisitionRecovery.block_inventory(f.c, f.maintenance, f.path)

    assert [[false]] = admission(f)
    assert {:ok, ^identity} = Recovery.offline_identity(f.c.db)
    assert {:ok, ^digest} = AcquisitionRecovery.verify_inventory_file(f.c, f.path)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(f.c.db)
    bytes = File.read!(f.path)
    File.write!(f.path, binary_part(bytes, 0, byte_size(bytes) - 1))
    assert {:error, _} = AcquisitionRecovery.verify_inventory_file(f.c, f.path)
    assert {:ok, ^identity} = Recovery.offline_identity(f.c.db)
    assert [[false]] = admission(f)

    assert {:error, :database_pool_not_ready} =
             Postgres.start_link(url: f.target, pool_size: 1, ready_timeout: 500)
  end

  test "artifact mismatch after blocking retains database inhibition and no inventory", f do
    File.write!(Path.join(f.c.artifact_dir, "unaccounted"), "retained")

    assert {:error, :unaccounted_root_artifacts} =
             AcquisitionRecovery.block_inventory(f.c, f.maintenance, f.path)

    assert [[false]] = admission(f)
    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(f.c.db)
    refute File.exists?(f.path)

    assert {:error, :database_pool_not_ready} =
             Postgres.start_link(url: f.target, pool_size: 1, ready_timeout: 500)
  end

  test "reconcile_file requires exact cluster, timeline and cut LSN before unblocking", f do
    assert {:ok, %{identity: identity, semantic_inventory_sha256: digest}} =
             AcquisitionRecovery.block_inventory(f.c, f.maintenance, f.path)

    cut_path = Path.join(Path.dirname(f.path), "backup-cut.json")
    manifest_sha = String.duplicate("b", 64)
    timeline = String.to_integer(identity["checkpoint_timeline"])

    valid_cut = %{
      "schema" => "medfabric.native-backup-cut.v1",
      "deployment_uuid" => identity["deployment_uuid"],
      "system_identifier" => identity["cluster_system_identifier"],
      "timeline_id" => timeline,
      "cut_lsn" => identity["blocked_cut_point"],
      "manifest_sha256" => manifest_sha
    }

    # Wrong cluster system_identifier refused even when LSN matches
    File.write!(cut_path, JSON.encode!(%{valid_cut | "system_identifier" => "999999999999999"}))

    assert {:error, :backup_cut_cluster_mismatch} =
             AcquisitionRecovery.reconcile_file(f.c, f.path, cut_path)

    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(f.c.db)

    # Higher timeline than live cluster refused
    File.write!(cut_path, JSON.encode!(%{valid_cut | "timeline_id" => timeline + 1}))

    assert {:error, :backup_cut_timeline_mismatch} =
             AcquisitionRecovery.reconcile_file(f.c, f.path, cut_path)

    assert {:ok, %{recovery_state: "blocked"}} = Postgres.identity(f.c.db)

    # Matching native cluster, timeline, cut LSN and full streaming + cold proof unblocks atomically
    File.write!(cut_path, JSON.encode!(valid_cut))

    assert {:ok,
            %{
              recovery_state: "current",
              reconciliation_digest: ^digest,
              system_identifier: sys_id
            }} = AcquisitionRecovery.reconcile_file(f.c, f.path, cut_path)

    assert sys_id == identity["cluster_system_identifier"]
    assert {:ok, %{recovery_state: "current"}} = Postgres.identity(f.c.db)
  end

  defp admission(f) do
    Postgrex.query!(
      Postgres.pool(f.maintenance),
      "SELECT datallowconn FROM pg_database WHERE datname=$1",
      [f.name]
    ).rows
  end
end
