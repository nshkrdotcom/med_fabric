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
end
