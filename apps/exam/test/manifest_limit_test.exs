defmodule MedFabric.Exam.ManifestLimitTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.AcquisitionManifest
  @moduletag :tmp_dir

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
end
