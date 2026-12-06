defmodule MedFabric.Handheld.PreparedIdentityTest do
  use ExUnit.Case, async: true
  alias MedFabric.Handheld.Spool
  @moduletag timeout: 60_000
  @support Path.expand("../../exam/test/support/source_barrier.exs", __DIR__)
  @source_root Path.expand("../../..", __DIR__)

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-prepared-" <>
          Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    credential = Path.join(root, "credential")
    File.write!(credential, String.duplicate("x", 32))
    File.chmod!(credential, 0o600)

    config = %{
      "server" => "wss://127.0.0.1:1",
      "credential_file" => credential,
      "spool_root" => root,
      "acquisition" => "acq",
      "encounter" => "enc",
      "device" => "device",
      "seed" => 1,
      "seconds" => 1
    }

    %{config: config, spool: Path.join(root, "acq")}
  end

  test "hard kill before and after durable prepare; cold boot retains exact identity",
       %{config: config, spool: spool} do
    before = launch(config, :before_prepare)
    await_cut(before, "before_prepare")
    refute File.exists?(Path.join(spool, "identity.json"))
    kill(before, spool)

    first = launch(config, :before_hello)
    await_cut(first, "before_hello")
    path = Path.join(spool, "identity.json")
    bytes = File.read!(path)
    {:ok, prepared} = MedEx.CanonicalJSON.decode(bytes, MedEx.CanonicalJSON.limits(16_384, 512))
    assert MedEx.CanonicalJSON.encode(prepared) == bytes
    assert prepared["boot"] != nil
    refute Map.has_key?(prepared, "origin_us")
    refute File.exists?(Path.join(spool, "source_started.json"))
    refute bytes =~ config["credential_file"]
    assert {:error, :spool_already_owned} = Spool.start_link(root: spool, queue: "root")
    kill(first, spool)

    # Missing required field in identity.json refuses with permanent exit status 78 before hello.
    broken = Map.delete(prepared, "boot")
    File.chmod!(path, 0o600)
    File.write!(path, MedEx.CanonicalJSON.encode(broken))
    File.chmod!(path, 0o400)
    bad_schema = launch(config, :before_hello)
    await_refusal(bad_schema)
    File.chmod!(path, 0o600)
    File.write!(path, bytes)

    second = launch(config, :before_hello)
    await_cut(second, "before_hello")
    assert File.read!(path) == bytes
    kill(second, spool)

    # The changed configuration must not reach the pre-hello barrier.
    wrong = launch(Map.put(config, "seed", 2), :before_hello)
    await_refusal(wrong)
    assert File.read!(path) == bytes

    # A noncanonical byte representation is a permanent integrity refusal too.
    File.write!(path, bytes <> "\n")
    invalid = launch(config, :before_hello)
    await_refusal(invalid)
    assert File.read!(path) == bytes <> "\n"
  end

  defp launch(config, point) do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    anchors = [
      {"    install_source_identity(owner, identity, marker)",
       "    MedFabric.SourceBarrier.before(:before_prepare, fn -> install_source_identity(owner, identity, marker) end)"},
      {"      initial = initial_admission(identity, sources)",
       "      initial = MedFabric.SourceBarrier.before(:before_hello, fn -> initial_admission(identity, sources) end)"}
    ]

    script = """
    Code.require_file(#{inspect(@support)})
    alias MedFabric.Handheld.{Diagnostics, Session}
    alias MedFabric.SourceBarrier
    Code.ensure_loaded!(Session)
    {:ok, _} = Application.ensure_all_started(:mf_handheld)
    source = SourceBarrier.source("apps/handheld/lib/mf_handheld/session.ex", #{inspect(@source_root)})
    SourceBarrier.with_source(Session, source, #{inspect(anchors)}, fn ->
      SourceBarrier.arm(#{inspect(point)}, :any)
      {worker, ref} = spawn_monitor(fn -> Session.run(#{inspect(config)}, "paired_exam") end)
      receive do
        {:fabric_barrier, ^worker, cut, _, :before} ->
          IO.puts("PREPARED_CUT " <> Atom.to_string(cut))
          receive do after 15_000 -> System.halt(21) end
        {:DOWN, ^ref, :process, ^worker, reason} ->
          System.halt(Diagnostics.exit_status(reason))
      after
        15_000 -> System.halt(22)
      end
    end)
    """

    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      {:line, 4096},
      {:args, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script]}
    ])
  end

  defp await_cut(port, cut) do
    expected = "PREPARED_CUT " <> cut

    receive do
      {^port, {:data, {_, ^expected}}} -> :ok
      {^port, {:data, _}} -> await_cut(port, cut)
      {^port, {:exit_status, status}} -> flunk("child exited before cut: #{status}")
    after
      10_000 -> flunk("prepared cut not reached")
    end
  end

  defp await_refusal(port) do
    receive do
      {^port, {:data, {_, "PREPARED_CUT " <> _}}} -> flunk("invalid identity reached hello")
      {^port, {:data, _}} -> await_refusal(port)
      {^port, {:exit_status, status}} -> assert status == 78
    after
      10_000 -> flunk("permanent refusal did not retire")
    end
  end

  defp kill(port, spool) do
    {:os_pid, pid} = Port.info(port, :os_pid)
    assert {_, 0} = System.cmd("kill", ["-KILL", to_string(pid)])
    assert_receive {^port, {:exit_status, 137}}, 5_000
    await_flock(Path.join(spool, "spool.lock"), System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_flock(path, deadline) do
    case System.cmd("flock", ["-n", path, "true"]) do
      {_, 0} ->
        :ok

      _ ->
        assert System.monotonic_time(:millisecond) < deadline
        Process.sleep(20)
        await_flock(path, deadline)
    end
  end
end
