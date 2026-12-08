defmodule MedFabric.Exam.ManifestLimitTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.{AcquisitionManifest, DeviceRootLock}

  test "an oversized manifest is refused before opening it for evidence reads" do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    root = Path.join(System.tmp_dir!(), "mf-exam-manifest-" <> suffix)
    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    File.chmod!(root, 0o700)

    owner =
      start_supervised!(
        {DeviceRootLock,
         name: nil, root: root, deployment_uuid: "00000000-0000-4000-8000-000000000002"}
      )

    context = %{artifact_dir: root, root_owner: owner}
    bytes = MedEx.CanonicalJSON.encode(%{"test" => "manifest"})
    digest = MedEx.Serialization.sha256(bytes)
    path = AcquisitionManifest.manifest_path(context, "acq", digest)
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    File.chmod!(Path.dirname(dir), 0o700)
    File.chmod!(dir, 0o700)
    File.write!(path, bytes)
    assert {:ok, ^bytes} = AcquisitionManifest.read_manifest(context, "acq", digest)
    {:ok, fd} = :file.open(path, [:read, :write, :raw, :binary])

    try do
      {:ok, 67_108_864} = :file.position(fd, 67_108_864)
      :ok = :file.write(fd, <<0>>)
    after
      :file.close(fd)
    end

    assert {:error, :unsafe_manifest} =
             AcquisitionManifest.read_manifest(context, "acq", digest)
  end
end
