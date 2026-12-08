# From apps/exam: mix run --no-start ../../ops/recovery.exs -- <command> ...
# No Exam application, endpoint, sender, or writer supervisor is started here.
defmodule MedFabric.OfflineRecoveryCLI do
  @moduledoc false
  alias MedFabric.Exam.{AcquisitionRecovery, Context, DeviceRootLock, LogPrivacy}
  alias MedFabric.Store.{Postgres, Recovery}

  def run(argv) do
    case OptionParser.parse(Enum.reject(argv, &(&1 == "--")),
           strict: [
             config: :string,
             inventory: :string,
             backup_cut: :string,
             expected_digest: :string
           ]
         ) do
      {opts, [command], []}
      when command in ~w(status block inventory verify reconcile confirm_reconciled) ->
        with {:ok, path} <- Keyword.fetch(opts, :config),
             {:ok, bytes, _} <- MedEx.Storage.File.read_bounded_regular_file(path, 65_536),
             {:ok, config} <- JSON.decode(bytes),
             :ok <- LogPrivacy.install(),
             {:ok, _} <- Application.ensure_all_started(:mf_store) do
          with_offline_owner(config, command, opts)
        end

      _ ->
        {:error, :invalid_recovery_command}
    end
  end

  defp with_offline_owner(
         %{"artifact_dir" => root, "deployment_uuid" => uuid, "database_url" => url} = config,
         command,
         opts
       )
       when is_binary(root) and is_binary(uuid) and is_binary(url) do
    with true <- Path.type(root) == :absolute and root == Path.expand(root),
         {:ok, owner} <-
           DeviceRootLock.start_link(
             name: __MODULE__,
             root: root,
             deployment_uuid: uuid,
             existing_only: true
           ) do
      try do
        with {:ok, pool} <- Postgres.start_link(url: url, pool_size: 1) do
          try do
            db = %Postgres{pool: pool, lane: :offline}

            context = %Context{
              db: db,
              root_owner: owner,
              artifact_dir: root,
              registry: nil,
              writers: nil,
              pubsub: nil
            }

            with {:ok, :ok} <- Postgres.verify_existing(db, uuid),
                 do: execute(command, context, opts, config["maintenance_database_url"])
          after
            GenServer.stop(pool, :normal, 5_000)
          end
        end
      after
        GenServer.stop(owner, :normal, 35_000)
      end
    else
      false -> {:error, :absolute_artifact_root_required}
      error -> error
    end
  end

  defp with_offline_owner(_, _, _), do: {:error, :invalid_configuration}

  defp execute("status", context, _, _), do: Postgres.identity(context.db)

  defp execute("confirm_reconciled", context, opts, _maintenance_url) do
    with {:ok, digest} <- Keyword.fetch(opts, :expected_digest),
         {:ok, uuid} <- GenServer.call(context.root_owner, :deployment_identity, 1_000),
         {:ok, :current} <- Recovery.confirm_reconciled(context.db, uuid, digest) do
      {:ok, %{historical_reconciliation_digest: digest, deployment_uuid: uuid}}
    else
      :error -> {:error, :expected_digest_required}
      error -> error
    end
  end

  defp execute("block", context, opts, maintenance_url) do
    with_maintenance(maintenance_url, &block(context, Keyword.fetch(opts, :inventory), &1))
  end

  defp execute(command, context, opts, maintenance_url) when command in ~w(inventory verify) do
    with {:ok, path} <- Keyword.fetch(opts, :inventory),
         true <- Path.type(path) == :absolute,
         {:ok, :ok} <- exclude_writers(context.db, maintenance_url) do
      case command do
        "inventory" -> AcquisitionRecovery.inventory_file(context, path)
        "verify" -> AcquisitionRecovery.verify_inventory_file(context, path)
      end
    else
      _ -> {:error, :offline_inventory_unverified}
    end
  end

  defp execute("reconcile", context, opts, maintenance_url) do
    with {:ok, inv_path} <- Keyword.fetch(opts, :inventory),
         {:ok, cut_path} <- Keyword.fetch(opts, :backup_cut),
         true <- Path.type(inv_path) == :absolute and Path.type(cut_path) == :absolute,
         {:ok, :ok} <- exclude_writers(context.db, maintenance_url) do
      AcquisitionRecovery.reconcile_file(context, inv_path, cut_path)
    else
      :error -> {:error, :native_backup_cut_proof_required}
      false -> {:error, :native_backup_cut_proof_required}
      error -> error
    end
  end

  defp block(context, {:ok, path}, maintenance),
    do: AcquisitionRecovery.block_inventory(context, maintenance, path)

  defp block(context, :error, maintenance) do
    with {:ok, :ok} <- Recovery.exclude_writers(context.db, maintenance),
         do: Recovery.block_offline(context.db)
  end

  defp exclude_writers(db, url),
    do: with_maintenance(url, &Recovery.exclude_writers(db, &1))

  defp with_maintenance(url, operation) when is_binary(url) do
    with {:ok, pool} <- Postgres.start_link(url: url, pool_size: 1) do
      try do
        operation.(%Postgres{pool: pool, lane: :offline})
      after
        GenServer.stop(pool, :normal, 5_000)
      end
    end
  end

  defp with_maintenance(_, _), do: {:error, :maintenance_database_url_required}
end

result =
  try do
    MedFabric.OfflineRecoveryCLI.run(System.argv())
  rescue
    _ -> {:error, :recovery_failed}
  catch
    :exit, _ -> {:error, :recovery_failed}
  end

case result do
  {:ok, result} ->
    IO.puts(JSON.encode!(%{status: "completed", result: result}))

  _ ->
    IO.puts(:stderr, "Recovery refused or unverified; keep service stopped")
    System.halt(1)
end
