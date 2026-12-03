Code.require_file("../../../ops/test_support/source_barrier.exs", __DIR__)

defmodule MedFabric.Handheld.DeviceControlReleaseTest do
  # The barrier hot-reloads the module shared by this VM.
  use ExUnit.Case, async: false
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{DeviceControl, Paired}
  alias MedFabric.SourceBarrier, as: Barrier
  @root Path.expand("../../..", __DIR__)

  for mutation <- [:committed_boundary, :replacement_ticket] do
    test "release is atomic and ticket-bound across #{mutation}" do
      table = :ets.new(:control_release, [:set, :public])
      ticket = make_ref()
      binding = %{"acquisition" => "acq", "profile" => "paired_exam"}
      deadline = System.monotonic_time(:millisecond) + 5_000
      authority = %{binding: binding, deadline: deadline}
      slot = {:control, ticket, self(), %{"boot" => "boot"}, authority, :apply, :waiting}
      :ets.insert(table, [slot, {:authority, binding, deadline}, {:device_control, self()}])

      path = Barrier.source("apps/handheld/lib/mf_handheld/device_control.ex", @root)
      anchor = ":ets.select_delete(table, [{{:control, ticket, :_, :_, :_, :_, :_}, [], [true]}])"
      patched = "MedFabric.SourceBarrier.before_call(:release, fn -> #{anchor} end)"

      Barrier.with_source(DeviceControl, path, [{anchor, patched}], fn ->
        timer = Process.send_after(self(), :unused, 30_000)
        state = %{table: table, pending: %{ticket: ticket, timer: timer}}

        {owner, monitor} =
          spawn_monitor(fn ->
            receive do
              :release -> DeviceControl.terminate(:normal, state)
            end
          end)

        try do
          Barrier.arm(:release, owner)
          send(owner, :release)
          assert_receive {:media_barrier, ^owner, :release, resume, :before}, 1_000
          expected = mutate(unquote(mutation), table, slot)
          send(owner, {:media_continue, resume})
          assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 1_000
          assert :ets.lookup(table, :control) == expected
        after
          Barrier.disarm()
          Process.cancel_timer(timer)
          if Process.alive?(owner), do: Process.exit(owner, :kill)
        end
      end)
    end
  end

  defp mutate(:replacement_ticket, table, slot) do
    replacement = put_elem(slot, 1, make_ref())
    :ets.insert(table, replacement)
    [replacement]
  end

  defp mutate(:committed_boundary, table, slot) do
    {_, spec} =
      Paired.sources(%{
        "acquisition" => "acq",
        "device" => "device",
        "boot" => "boot",
        "seed" => 1
      })["audio"]

    {:ok, raw} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: spec.source_epoch,
        config_epoch: 0,
        sequence: 0,
        first_sample: 0,
        sample_count: 960,
        payload: :binary.copy(<<0>>, 1920)
      })

    :ok = DeviceControl.batch_committed(table, spec, [{0, raw, 1, 960}])
    ticket = elem(slot, 1)
    assert_receive {:batch_committed, ^ticket}

    assert [{:control, ^ticket, _, _, _, :apply, %{first_sample: 0}}] =
             :ets.lookup(table, :control)

    []
  end
end
