defmodule MedFabric.Handheld.SpoolLifecycleTest do
  # Faults and source instrumentation run only in disposable, isolated VMs.
  use ExUnit.Case, async: true
  @moduletag timeout: 60_000

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-spool-lifecycle-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  for fault <- [:root, :queue, :single_root, :metadata_root, :guardian, :port] do
    test "#{fault} loss during an admitted write fails the disposable VM closed", %{root: root} do
      fault = unquote(fault)

      script = """
      {owner, queue, state} = open.(#{unquote(fault not in [:single_root, :metadata_root])})
      point = #{unquote(inspect(if fault == :metadata_root, do: :metadata_install, else: :batch_install))}
      SourceBarrier.arm(point, queue)

      writer = Task.async(fn ->
        if #{unquote(fault == :metadata_root)},
          do: Spool.write_metadata(owner, "result.json", "{}"),
          else: write.(queue)
      end)

      Process.unlink(writer.pid)

      receive do
        {:fabric_barrier, ^queue, ^point, _, :before} -> :ok
      after
        5_000 -> System.halt(20)
      end

      {_, 1} = System.cmd("flock", ["-n", Path.join(root, "spool.lock"), "true"])
      IO.puts("SPOOL_ADMITTED_WRITE #{fault}")

      case #{inspect(fault)} do
        :root -> Process.exit(owner, :kill)
        :queue -> Process.exit(queue, :kill)
        :single_root -> Process.exit(owner, :kill)
        :metadata_root -> Process.exit(owner, :kill)
        :guardian -> Process.exit(state.guardian, :kill)
        :port -> Port.close(state.owner)
      end

      receive do
      after
        2_000 -> System.halt(20)
      end
      """

      {output, status} = run_child(root, script, true)
      assert output =~ "SPOOL_ADMITTED_WRITE #{fault}", output
      assert status == 1, output
    end
  end

  test "a killed metadata caller cannot retire the admitted root write", %{root: root} do
    script = ~S"""
    {:ok, owner} = Spool.start_link(root: root, queue: "root")
    Process.unlink(owner)
    SourceBarrier.arm(:metadata_install, owner)
    bytes = JSON.encode!(%{"status" => "interrupted", "failure" => "fixture"})
    writer = Task.async(fn -> Spool.write_metadata(owner, "result.json", bytes) end)
    Process.unlink(writer.pid)

    token =
      receive do
        {:fabric_barrier, ^owner, :metadata_install, token, :before} -> token
      after
        5_000 -> System.halt(20)
      end

    Process.exit(writer.pid, :kill)
    ref = writer.ref
    receive do {:DOWN, ^ref, :process, _, :killed} -> :ok end
    stopping = Task.async(fn -> GenServer.stop(owner, :shutdown, 35_000) end)
    {_, 1} = System.cmd("flock", ["-n", Path.join(root, "spool.lock"), "true"])
    {:error, :spool_already_owned} = Spool.start_link(root: root)
    send(owner, {:fabric_continue, token})
    :ok = Task.await(stopping, 5_000)
    ^bytes = File.read!(Path.join(root, "result.json"))
    {:ok, reopened} = Spool.start_link(root: root)
    :ok = GenServer.stop(reopened)
    IO.puts("SPOOL_METADATA_RETIRED")
    """

    {output, status} = run_child(root, script, true)
    assert status == 0, output
    assert output =~ "SPOOL_METADATA_RETIRED", output
  end

  test "root shutdown retains flock through queue retirement and permits immediate reopen", %{
    root: root
  } do
    script = ~S"""
    {owner, queue, state} = open.(true)
    SourceBarrier.arm(:batch_install, queue)
    SourceBarrier.arm(:queue_drain, owner)
    SourceBarrier.arm(:queue_quiescent, queue)
    writer = Task.async(fn -> write.(queue) end)

    batch_token =
      receive do
        {:fabric_barrier, ^queue, :batch_install, token, :before} -> token
      after
        5_000 -> System.halt(20)
      end

    stopping = Task.async(fn -> GenServer.stop(owner, :shutdown, 35_000) end)

    receive do
      {:fabric_barrier, ^owner, :queue_drain, token, :before} ->
        true = Process.alive?(queue)
        {_, 1} = System.cmd("flock", ["-n", Path.join(root, "spool.lock"), "true"])
        send(owner, {:fabric_continue, token})
    after
      5_000 -> System.halt(20)
    end

    send(queue, {:fabric_continue, batch_token})

    receive do
      {:fabric_barrier, ^queue, :queue_quiescent, token, :before} ->
        true = Process.alive?(owner)
        {_, 1} = System.cmd("flock", ["-n", Path.join(root, "spool.lock"), "true"])
        {:error, :spool_already_owned} = Spool.start_link(root: root)
        send(queue, {:fabric_continue, token})
    after
      5_000 -> System.halt(20)
    end

    :ok = Task.await(writer, 5_000)
    :ok = Task.await(stopping, 5_000)
    false = Process.alive?(queue)
    nil = Port.info(state.owner)
    {:ok, reopened} = Spool.start_link(root: root)
    :ok = Spool.register(reopened, spec)
    {:ok, ^raw} = Spool.get(reopened, "audio", {0, 0})
    :ok = GenServer.stop(reopened)
    IO.puts("SPOOL_REOPENED")
    """

    {output, status} = run_child(root, script, true)
    assert status == 0, output
    assert output =~ "SPOOL_REOPENED", output
  end

  test "known child admission failures release their exact queue ownership", %{root: root} do
    script = ~S"""
    {:ok, owner} = Spool.start_link(root: root, queue: "root")
    Process.unlink(owner)
    1 = :erlang.trace(owner, true, [:receive])

    for options <- [[root: root <> "-other"], [root: root, limit: 0]] do
      {:error, _} = Spool.start_link(options ++ [root_owner: owner, queue: "audio"])

      receive do
        {:trace, ^owner, :receive, {:queue_quiescent, "audio", _, _}} -> :ok
      after
        5_000 -> System.halt(20)
      end

      0 = map_size(:sys.get_state(owner).queue_owners)
    end

    1 = :erlang.trace(owner, false, [:receive])
    {:ok, queue} = Spool.start_link(root: root, root_owner: owner, queue: "audio")
    Process.unlink(queue)
    :ok = Spool.register(queue, spec)
    :ok = write.(queue)
    :ok = GenServer.stop(owner, :shutdown, 35_000)
    false = Process.alive?(queue)
    {:ok, reopened} = Spool.start_link(root: root)
    :ok = GenServer.stop(reopened)
    IO.puts("SPOOL_REFUSAL_RETIRED")
    """

    {output, status} = run_child(root, script, false)
    assert status == 0, output
    assert output =~ "SPOOL_REFUSAL_RETIRED", output
  end

  defp run_child(root, body, instrumented) do
    executable = System.find_executable("elixir") || flunk("Elixir child runtime required")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    support = Path.expand("../../../ops/test_support/source_barrier.exs", __DIR__)
    source_root = Path.expand("../../..", __DIR__)

    body =
      if instrumented do
        """
        source = SourceBarrier.source("apps/handheld/lib/mf_handheld/spool.ex", #{inspect(source_root)})
        SourceBarrier.with_source(Spool, source, #{inspect(substitutions())}, fn ->
          #{body}
        end)
        """
      else
        body
      end

    script = """
    Code.require_file(#{inspect(support)})
    alias MedFabric.Handheld.{Paired, Spool}
    alias MedFabric.SourceBarrier
    alias MedEx.Wire.FrameV1
    Code.ensure_loaded!(Spool)
    root = #{inspect(root)}
    spawn(fn -> receive do after 20_000 -> System.halt(21) end end)

    {_, spec} = Paired.sources(%{
      "device" => "fixture", "acquisition" => "acq", "boot" => "boot", "seed" => 1
    })["audio"]

    {:ok, raw} = FrameV1.encode(%FrameV1{
      stream_number: 1, source_epoch: 0, config_epoch: 0, sequence: 0,
      first_sample: 0, sample_count: 1, payload: <<4, 0>>
    })

    open = fn separate_queue ->
      {:ok, owner} = Spool.start_link(root: root, queue: if(separate_queue, do: "root", else: "audio"))
      Process.unlink(owner)

      queue =
        if separate_queue do
          {:ok, child} = Spool.start_link(root: root, root_owner: owner, queue: "audio")
          Process.unlink(child)
          child
        else
          owner
        end

      :ok = Spool.register(queue, spec)
      state = :sys.get_state(owner)
      {:connected, guardian} = Port.info(state.owner, :connected)
      true = guardian == state.guardian and guardian != owner
      {owner, queue, state}
    end

    write = fn queue -> Spool.put_batch_and_advance(queue, root, "audio", [{0, raw, 1, 1}]) end
    #{body}
    System.halt(0)
    """

    System.cmd(executable, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script], stderr_to_stdout: true)
  end

  defp substitutions do
    [
      {"      link_record!(path, bytes)\n",
       "      MedFabric.SourceBarrier.before(:batch_install, fn -> link_record!(path, bytes) end)\n"},
      {"      write!(path, bytes)\n",
       "      MedFabric.SourceBarrier.before(:metadata_install, fn -> write!(path, bytes) end)\n"},
      {"    Enum.each(state.queue_owners, &retire_queue(&1, deadline))",
       "    MedFabric.SourceBarrier.before(:queue_drain, fn -> Enum.each(state.queue_owners, &retire_queue(&1, deadline)) end)"},
      {"    send(state.root_owner, {:queue_quiescent, state.queue, self(), state.queue_token})",
       "    MedFabric.SourceBarrier.before(:queue_quiescent, fn -> send(state.root_owner, {:queue_quiescent, state.queue, self(), state.queue_token}) end)"}
    ]
  end
end
