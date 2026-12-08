Code.require_file("../test/support/integration_fixtures.exs", __DIR__)
Code.require_file("../test/support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.ManifestReadFaultTest do
  # Hot-reloads Storage.Objects and changes the process-wide TZ environment.
  use ExUnit.Case, async: false

  alias MedFabric.Exam.{
    AcquisitionManifest,
    AcquisitionRecovery,
    DeviceRootLock,
    IntegrationFixtures
  }

  alias MedFabric.SourceBarrier
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "unpublished preparation refuses a name that disappeared after enumeration", %{
    tmp_dir: root
  } do
    path = Path.join(root, "partial")
    File.write!(path, "retained")
    assert :ok = AcquisitionRecovery.unpublished_preparation(root)

    anchor = "      Enum.reduce_while(files, :ok, fn name, :ok ->"
    replacement = "      MedFabric.SourceBarrier.pause(:listed_preparation, files)\n" <> anchor

    SourceBarrier.with_source(AcquisitionRecovery, [{anchor, replacement}], fn ->
      SourceBarrier.arm(:listed_preparation, :any)
      parent = self()

      {worker, monitor} =
        spawn_monitor(fn ->
          send(
            parent,
            {:preparation_result, self(), AcquisitionRecovery.unpublished_preparation(root)}
          )
        end)

      assert_receive {:fabric_barrier, ^worker, :listed_preparation, token, ["partial"]}, 2_000
      File.rm!(path)
      send(worker, {:fabric_continue, token})
      assert_receive {:preparation_result, ^worker, {:error, {:read_failed, :enoent}}}, 2_000
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 2_000
    end)
  end

  for point <- [:open, :read], mutation <- [:replace, :grow, :truncate, :symlink] do
    prefix =
      if point == :open,
        do: ":ok <- hook.(:after_initial_lstat),\n         {:ok, fd} <- ",
        else: ""

    test "bounded FD read refuses #{mutation} at #{point}", %{tmp_dir: root} do
      context = manifest_context(root)
      bytes = MedEx.CanonicalJSON.encode(%{"schema" => "fixture", "value" => "original"})
      digest = MedEx.Serialization.sha256(bytes)
      path = AcquisitionManifest.manifest_path(context, "acq", digest)
      File.mkdir_p!(Path.dirname(path))
      File.chmod!(Path.dirname(path), 0o700)
      File.write!(path, bytes)
      assert {:ok, ^bytes} = AcquisitionManifest.read_manifest(context, "acq", digest)
      point = unquote(point)
      mutation = unquote(mutation)
      call = barrier_call(point)
      replacement = "MedFabric.SourceBarrier.before(#{inspect(point)}, fn -> #{call} end)"

      prefix = unquote(prefix)
      patches = [{prefix <> call, prefix <> replacement}]

      SourceBarrier.with_source(MedEx.Storage.Objects, patches, fn ->
        parent = self()

        {reader, monitor} =
          spawn_monitor(fn ->
            receive do
              :read -> :ok
            end

            result = AcquisitionManifest.read_manifest(context, "acq", digest)
            send(parent, {:read_result, self(), result})
          end)

        SourceBarrier.arm(point, reader)
        send(reader, :read)
        assert_receive {:fabric_barrier, ^reader, ^point, token, :before}, 2_000
        mutate_file(mutation, path, bytes)
        send(reader, {:fabric_continue, token})
        assert_receive {:read_result, ^reader, {:error, :unsafe_manifest}}, 2_000
        assert_receive {:DOWN, ^monitor, :process, ^reader, :normal}, 2_000
      end)
    end
  end

  test "a descriptor read failure is distinct from an invalid manifest", %{tmp_dir: root} do
    context = manifest_context(root)
    bytes = MedEx.CanonicalJSON.encode(%{"value" => "original"})
    digest = MedEx.Serialization.sha256(bytes)
    path = AcquisitionManifest.manifest_path(context, "acq", digest)
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    File.write!(path, bytes)

    SourceBarrier.with_source(
      MedEx.Storage.Objects,
      [
        {barrier_call(:read),
         "if(path == #{inspect(path)}, do: {:error, :eio}, else: #{barrier_call(:read)})"}
      ],
      fn ->
        assert {:error, {:read_failed, :eio}} =
                 AcquisitionManifest.read_manifest(context, "acq", digest)

        assert :sys.get_state(context.root_owner).scopes == %{}
      end
    )

    assert {:ok, ^bytes} = AcquisitionManifest.read_manifest(context, "acq", digest)
    File.write!(path, MedEx.CanonicalJSON.encode(%{"value" => "changed"}))
    assert {:error, :unsafe_manifest} = AcquisitionManifest.read_manifest(context, "acq", digest)
    assert :sys.get_state(context.root_owner).scopes == %{}
  end

  test "exhausted historical manifest parser bound is an inspection failure", %{tmp_dir: root} do
    context = manifest_context(root)
    bytes = String.duplicate("[", 17) <> "null" <> String.duplicate("]", 17)
    digest = MedEx.Serialization.sha256(bytes)
    path = AcquisitionManifest.manifest_path(context, "acq", digest)
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    File.write!(path, bytes)

    assert {:error, {:read_failed, :mej1_capacity}} =
             AcquisitionManifest.read_manifest(context, "acq", digest)

    assert :sys.get_state(context.root_owner).scopes == %{}
    assert File.read!(path) == bytes
  end

  defp manifest_context(root) do
    owner =
      start_supervised!(
        {DeviceRootLock,
         name: nil, root: root, deployment_uuid: "00000000-0000-4000-8000-000000000002"}
      )

    %{artifact_dir: root, root_owner: owner}
  end

  defp barrier_call(:open), do: ":file.open(path, [:raw, :binary, :read])"
  defp barrier_call(:read), do: ":file.read(fd, stamp.size + 1)"

  defp mutate_file(:replace, path, bytes) do
    File.rename!(path, path <> ".old")
    File.write!(path, bytes)
  end

  defp mutate_file(:grow, path, _bytes), do: File.write!(path, "excess", [:append])
  defp mutate_file(:truncate, path, _bytes), do: File.write!(path, "{}")

  defp mutate_file(:symlink, path, _bytes) do
    File.rename!(path, path <> ".old")
    File.ln_s!(path <> ".old", path)
  end

  test "stable FD identity uses POSIX timestamps independently of the local timezone", %{
    tmp_dir: root
  } do
    context = manifest_context(root)
    bytes = MedEx.CanonicalJSON.encode(%{"value" => "timezone-independent"})
    digest = MedEx.Serialization.sha256(bytes)
    path = AcquisitionManifest.manifest_path(context, "acq", digest)
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    File.write!(path, bytes)
    old = System.get_env("TZ")

    try do
      System.put_env("TZ", "Pacific/Honolulu")
      assert {:ok, ^bytes} = AcquisitionManifest.read_manifest(context, "acq", digest)
    after
      if old, do: System.put_env("TZ", old), else: System.delete_env("TZ")
    end
  end
end
