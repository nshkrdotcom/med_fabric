defmodule MedFabric.Handheld.SpoolOwnershipTest do
  use ExUnit.Case, async: true
  alias MedFabric.Handheld.Spool

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-refusal-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "failed spool initialization closes its acquired lock and success stays linked", %{
    root: root
  } do
    assert {:ok, spool} = Spool.start_link(root: root)
    assert :ok = GenServer.stop(spool)
    record = Path.join([root, "audio", "0-0.batch"])
    File.write!(record, "broken")

    # A valid namespace with a corrupt record fails after acquiring flock.
    assert {:error, :corrupt_spool} = Spool.start_link(root: root)
    assert File.read!(record) == "broken"
    File.rm!(record)

    # No retry or delay: failed initialization must have released its lock.
    assert {:ok, spool} = Spool.start_link(root: root)
    assert {:links, linked} = Process.info(self(), :links)
    assert spool in linked
    assert :ok = GenServer.stop(spool)
  end

  test "spool ownership is rechecked before operations after root replacement", %{root: root} do
    assert {:ok, spool} = Spool.start_link(root: root)
    moved = root <> "-moved"
    File.rename!(root, moved)
    on_exit(fn -> File.rm_rf!(moved) end)
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    ref = Process.monitor(spool)
    assert {:error, :unsafe_spool_root} = Spool.stats(spool)
    assert_receive {:DOWN, ^ref, :process, ^spool, :normal}
    assert File.ls!(root) == []
  end
end
