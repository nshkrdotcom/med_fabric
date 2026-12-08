defmodule MedFabric.Exam.PlaybackAdmissionTest do
  use ExUnit.Case, async: true
  alias MedEx.Storage.RootAuthority
  alias MedFabric.Exam.{AcquisitionWorkflow, DeviceRootLock}
  @unit 536_870_912
  @uuid "00000000-0000-4000-8000-000000000002"

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "mf-playback-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "read proofs never enlist a writable consumer and release is owner/token fenced", %{
    root: root
  } do
    {:ok, owner} = start_owner(root)
    token = make_ref()
    assert :ok = DeviceRootLock.acquire_playback(owner, token, now() + 1_000)
    assert {:ok, _} = RootAuthority.request(owner, root)
    refute Map.has_key?(:sys.get_state(owner).consumers, self())

    assert {:error, :playback_busy} =
             DeviceRootLock.acquire_playback(owner, make_ref(), now() + 1_000)

    send(owner, {:release_playback, owner, token})
    send(owner, {:release_playback, self(), make_ref()})
    send(owner, {:DOWN, make_ref(), :process, self(), :killed})
    assert map_size(:sys.get_state(owner).playbacks) == 1
    send(owner, {:release_playback, self(), token})
    assert :sys.get_state(owner).playbacks == %{}
    # Proof-only calls never enroll, and a tracked scope is released explicitly.
    assert {:ok, proof} = RootAuthority.request(owner, root)
    assert {:ok, scope} = RootAuthority.begin_consumer(owner, root, proof, :write)
    assert Map.has_key?(:sys.get_state(owner).scopes, scope)
    assert :ok = RootAuthority.check(owner, root, proof)
    assert :ok = RootAuthority.finish_consumer(owner, scope, :completed)
    assert :sys.get_state(owner).scopes == %{}
    GenServer.stop(owner)
  end

  test "expired allocation requests cannot create a resource charge or job", %{root: root} do
    {:ok, owner} = start_owner(root)
    cutoff = now() - 1

    assert {:error, :admission_expired} =
             DeviceRootLock.reserve_attempt(owner, "capture", "fence", 1, 1, :capture, cutoff)

    assert {:error, :admission_expired} = DeviceRootLock.verification_slot(owner, "job", cutoff)
    assert :sys.get_state(owner).resources == %{}
    assert :sys.get_state(owner).jobs == %{}
    GenServer.stop(owner)
  end

  test "capture headroom is charged at equality and one byte below", %{root: root} do
    for {bytes, second} <- [{4 * @unit, :ok}, {4 * @unit - 1, {:error, :playback_busy}}] do
      dir = Path.join(root, Integer.to_string(bytes))
      {:ok, owner} = start_owner(dir, memory_bytes: bytes)
      assert :ok = DeviceRootLock.reserve_attempt(owner, "capture", "fence", 1, 1)
      first = holder(owner)
      second_holder = holder(owner, second)
      if second == :ok, do: release(second_holder)
      release(first)
      assert :ok = DeviceRootLock.attempt_quiescent(owner, "fence")
      GenServer.stop(owner)
    end
  end

  test "two active streams refuse a second playback while a charged job supplies headroom", %{
    root: root
  } do
    {:ok, owner} = start_owner(root)
    assert :ok = DeviceRootLock.reserve_attempt(owner, "capture", "a", 1, 1)
    first = holder(owner)
    assert :ok = DeviceRootLock.reserve_attempt(owner, "capture", "b", 1, 1)
    holder(owner, {:error, :playback_busy})
    release(first)
    for fence <- ["a", "b"], do: assert(:ok == DeviceRootLock.attempt_quiescent(owner, fence))
    assert :ok = DeviceRootLock.verification_slot(owner, "job")
    one = holder(owner)
    two = holder(owner)
    holder(owner, {:error, :playback_busy})
    release(one)
    release(two)
    assert :ok = DeviceRootLock.verification_done(owner, "job")
    GenServer.stop(owner)
  end

  test "verification slot cannot retire with an outstanding physical scope", %{root: root} do
    {:ok, owner} = start_owner(root)
    assert :ok = DeviceRootLock.verification_slot(owner, "job")
    assert {:ok, proof} = RootAuthority.request(owner, root)
    assert {:ok, scope} = RootAuthority.begin_consumer(owner, root, proof, :write)

    assert {:error, :verification_cleanup_unknown} =
             DeviceRootLock.verification_done(owner, "job")

    assert %{owner: pid} = :sys.get_state(owner).jobs["job"]
    assert pid == self()
    assert Map.has_key?(:sys.get_state(owner).scopes, scope)
    assert :ok = RootAuthority.finish_consumer(owner, scope, :completed)
    assert :ok = DeviceRootLock.verification_done(owner, "job")
    assert :sys.get_state(owner).jobs == %{}
    GenServer.stop(owner)
  end

  test "shutdown consumes a release while the keep-alive reader stays alive", %{root: root} do
    {:ok, owner} = start_owner(root)
    {reader, token} = holder(owner)
    parent = self()
    trace = :trace.session_create(__MODULE__, self(), [])
    Process.unlink(owner)

    on_exit(fn ->
      send(reader, :stop)
      if Process.alive?(owner), do: GenServer.stop(owner, :shutdown, 35_000)
    end)

    try do
      1 = :trace.function(trace, {DeviceRootLock, :terminate, 2}, true, [:local])
      1 = :trace.process(trace, owner, true, [:call])

      {stopper, stopper_ref} =
        spawn_monitor(fn ->
          GenServer.stop(owner, :shutdown, 35_000)
          send(parent, :stopped)
        end)

      assert_receive {:trace, ^owner, :call, {DeviceRootLock, :terminate, [_reason, _state]}},
                     2_000

      send(owner, {:release_playback, owner, token})
      send(owner, {:DOWN, make_ref(), :process, reader, :normal})
      send(owner, {:release_playback, reader, token})
      assert_receive :stopped, 5_000
      assert Process.alive?(reader)
      assert_receive {:DOWN, ^stopper_ref, :process, ^stopper, :normal}, 1_000
      reader_ref = Process.monitor(reader)
      send(reader, :stop)
      assert_receive {:DOWN, ^reader_ref, :process, ^reader, :normal}, 1_000
    after
      :trace.session_destroy(trace)
    end
  end

  test "admission timeout starts no read and cancellation never targets a replacement root", %{
    root: root
  } do
    {:ok, owner} = start_owner(root)
    :ok = :sys.suspend(owner)
    parent = self()

    caller =
      spawn(fn ->
        result =
          AcquisitionWorkflow.with_segment(
            %{root_owner: owner},
            "enc",
            "id",
            "actor",
            "digest",
            "audio",
            "0",
            "sha",
            fn _, _, _ -> send(parent, :read_started) end
          )

        send(parent, {:result, self(), result})
      end)

    assert_receive {:result, ^caller, {:error, :playback_busy}}, 2_000
    refute_received :read_started
    :ok = :sys.resume(owner)
    assert :sys.get_state(owner).playbacks == %{}
    GenServer.stop(owner)
  end

  defp start_owner(root, opts \\ []) do
    DeviceRootLock.start_link([name: nil, root: root, deployment_uuid: @uuid] ++ opts)
  end

  defp holder(owner, expected \\ :ok) do
    parent = self()

    pid =
      spawn(fn ->
        token = make_ref()
        result = DeviceRootLock.acquire_playback(owner, token, now() + 1_000)
        send(parent, {:held, self(), token, result})

        if result == :ok do
          receive do
            :release ->
              send(owner, {:release_playback, self(), token})
              # Observe the release before reporting handoff to another caller.
              :sys.get_state(owner)
              # The read owner remains alive after handoff.
              send(parent, {:released, self()})

              receive do
                :stop -> :ok
              end

            :stop ->
              :ok
          end
        end
      end)

    assert_receive {:held, ^pid, token, ^expected}
    {pid, token}
  end

  defp release({pid, _}) do
    send(pid, :release)
    assert_receive {:released, ^pid}
    send(pid, :stop)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
