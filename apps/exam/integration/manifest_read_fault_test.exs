Code.require_file("support/fixtures.exs", __DIR__)
Code.require_file("../../../ops/test_support/source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.ManifestReadFaultTest do
  use ExUnit.Case, async: false
  alias MedFabric.Exam.{AcquisitionManifest, IntegrationFixtures}
  alias MedFabric.SourceBarrier
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "an oversized manifest is refused before opening it for evidence reads", %{tmp_dir: root} do
    context = %{artifact_dir: root}
    path = AcquisitionManifest.manifest_path(context, "acq", String.duplicate("0", 64))
    File.mkdir_p!(Path.dirname(path))
    {:ok, fd} = :file.open(path, [:write, :raw, :binary, :exclusive])

    try do
      {:ok, 67_108_864} = :file.position(fd, 67_108_864)
      :ok = :file.write(fd, <<0>>)
    after
      :file.close(fd)
    end

    assert {:error, :unsafe_manifest} =
             AcquisitionManifest.read_manifest(context, "acq", String.duplicate("0", 64))
  end

  for point <- [:open, :read], mutation <- [:replace, :grow, :truncate, :symlink] do
    test "bounded FD read refuses #{mutation} at #{point}", %{tmp_dir: root} do
      context = %{artifact_dir: root}
      bytes = MedEx.CanonicalJSON.encode(%{"schema" => "fixture", "value" => "original"})
      digest = MedEx.Serialization.sha256(bytes)
      path = AcquisitionManifest.manifest_path(context, "acq", digest)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
      assert {:ok, ^bytes} = AcquisitionManifest.read_manifest(context, "acq", digest)
      point = unquote(point)
      mutation = unquote(mutation)
      call = barrier_call(point)
      replacement = "MedFabric.SourceBarrier.before(#{inspect(point)}, fn -> #{call} end)"

      SourceBarrier.with_source(MedEx.Storage.Objects, [{call, replacement}], fn ->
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

  defp barrier_call(:open), do: ":file.open(String.to_charlist(path), [:raw, :binary, :read])"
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
    context = %{artifact_dir: root}
    bytes = MedEx.CanonicalJSON.encode(%{"value" => "timezone-independent"})
    digest = MedEx.Serialization.sha256(bytes)
    path = AcquisitionManifest.manifest_path(context, "acq", digest)
    File.mkdir_p!(Path.dirname(path))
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
