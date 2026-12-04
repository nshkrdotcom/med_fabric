defmodule MedFabric.Exam.RootStartupPrivacyTest do
  # Captures VM-wide startup/crash diagnostics.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias MedFabric.Exam.DeviceRootLock
  @uuid "00000000-0000-4000-8000-000000000002"

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-root-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "expected root refusal does not crash a non-trapping caller or expose its namespace", %{
    root: root
  } do
    sentinel = "synthetic-root-secret-e6df08f1"
    File.write!(Path.join(root, sentinel), sentinel)

    log =
      capture_log(fn ->
        assert {:error, :unmarked_artifact_namespace} =
                 DeviceRootLock.start_link(
                   name: __MODULE__.Owner,
                   root: root,
                   deployment_uuid: @uuid
                 )
      end)

    assert Process.alive?(self())
    assert Process.whereis(__MODULE__.Owner) == nil
    refute log =~ sentinel
    refute log =~ "crasher"
  end
end
