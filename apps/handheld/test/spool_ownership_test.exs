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

  test "active spool namespace or lock replacement fail-stops the owning VM", %{root: root} do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    for fault <- [:root, :lock] do
      target = Path.join(root, Atom.to_string(fault))

      script = """
      root = #{inspect(target)}
      File.mkdir!(root)
      File.chmod!(root, 0o700)
      {:ok, spool} = MedFabric.Handheld.Spool.start_link(root: root)
      IO.puts("active spool ready")
      case #{inspect(fault)} do
        :root ->
          File.rename!(root, root <> "-moved")
          File.mkdir!(root)
          File.chmod!(root, 0o700)
        :lock ->
          lock = Path.join(root, "spool.lock")
          File.rename!(lock, lock <> "-moved")
          File.write!(lock, "")
          File.chmod!(lock, 0o600)
      end
      MedFabric.Handheld.Spool.stats(spool)
      System.halt(20)
      """

      {output, status} =
        System.cmd(executable, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script],
          stderr_to_stdout: true
        )

      assert output =~ "active spool ready", output
      assert status == 1, output
      if fault == :root, do: assert(File.ls!(target) == [])
      if fault == :lock, do: assert(File.read!(Path.join(target, "spool.lock")) == "")
    end
  end
end
