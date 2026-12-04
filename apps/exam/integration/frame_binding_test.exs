Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.FrameBindingIntegrationTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false
  alias MedEx.Wire.FrameV1
  alias MedFabric.Exam.{AcquisitionIngress, Context, IntegrationFixtures}
  alias MedFabric.Store.AcquisitionSessions, as: S
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  for {name, changes, expected} <- [
        {"handle", %{stream_number: 2}, :invalid_frame},
        {"epoch", %{source_epoch: 1}, :invalid_frame},
        {"signed coordinate", %{sequence: 9_223_372_036_854_775_807}, :invalid_frame},
        {"stride", %{payload: <<0>>}, :stride_mismatch},
        {"sample count", %{sample_count: 961}, :invalid_sample_count}
      ] do
    test "the ingress caller preserves its #{name} refusal", %{tmp_dir: root} do
      context = IntegrationFixtures.context(root)
      {bind, spec, _, _} = IntegrationFixtures.browser(context)
      {:ok, owner, _} = AcquisitionIngress.open(context, bind, "audio", spec.descriptor_ref)
      {:ok, wire} = FrameV1.decode(IntegrationFixtures.frame())
      {:ok, raw} = FrameV1.encode(struct!(wire, unquote(Macro.escape(changes))))

      assert {:error, {:not_committed, unquote(expected)}} =
               AcquisitionIngress.call(owner, {:frame, raw})

      assert {:ok, attempts} =
               S.settlement(Context.effects(context), bind.id, fn tx, _ ->
                 S.attempts(tx, bind.id, "audio")
               end)

      assert Enum.all?(attempts, &(&1.receipt == nil or &1.receipt["durable_sample"] == "0"))
    end
  end

  test "a bound ingress batch performs no descriptor digest work and keeps unknown vs zero", %{
    tmp_dir: root
  } do
    context = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(context)
    {:ok, owner, _} = AcquisitionIngress.open(context, bind, "audio", spec.descriptor_ref)
    :erlang.trace_pattern({MedEx.Serialization, :descriptor_ref, 1}, true, [:local])
    :erlang.trace(owner, true, [:call, {:tracer, self()}])

    try do
      for n <- 0..7 do
        if n == 4, do: assert({:ok, _} = AcquisitionIngress.call(owner, :checkpoint))
        {:ok, wire} = FrameV1.decode(IntegrationFixtures.frame(n, n * 2))
        {:ok, raw} = FrameV1.encode(%{wire | config_epoch: if(n < 4, do: 0, else: :unknown)})
        assert {:ok, _} = AcquisitionIngress.call(owner, {:frame, raw})
      end

      assert {:ok, _} = AcquisitionIngress.call(owner, :checkpoint)
      delivered = :erlang.trace_delivered(owner)
      assert_receive {:trace_delivered, ^owner, ^delivered}
      refute_received {:trace, ^owner, :call, {MedEx.Serialization, :descriptor_ref, _}}
    after
      :erlang.trace_pattern({MedEx.Serialization, :descriptor_ref, 1}, false, [:local])
    end

    assert {:ok, %{terminal: true}} = AcquisitionIngress.call(owner, {:finish, "8", "16", nil})
  end
end
