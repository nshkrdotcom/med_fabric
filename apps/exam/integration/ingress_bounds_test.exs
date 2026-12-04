Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.IngressBoundsTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false
  alias MedEx.{CanonicalJSON, Receipt}
  alias MedEx.Wire.Credit
  alias MedFabric.Exam.{AcquisitionIngress, IntegrationFixtures}
  alias MedFabric.ExamWeb.AcquisitionSocket
  alias MedFabric.Store.AcquisitionSessions, as: S
  @max 9_223_372_036_854_775_807
  setup context, do: IntegrationFixtures.trusted_tmp(context)

  test "socket rejects persisted coordinate overflow before a writer call or ledger change", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)

    {:ok, owner, %{receipt: initial}} =
      AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)

    socket = socket(c, bind, owner, initial)

    for {sequence, first} <- [{@max, 0}, {@max + 1, 0}, {0xFFFFFFFFFFFFFFFF, 0}, {0, @max - 1}] do
      raw = IntegrationFixtures.frame(sequence, first)

      assert {:stop, :normal, 1008, {:text, "acquisition_request_denied"}, ^socket} =
               AcquisitionSocket.handle_in({raw, [opcode: :binary]}, socket)

      assert Process.alive?(owner)
    end

    assert {:ok, %{receipt: ^initial}} = AcquisitionIngress.call(owner, :checkpoint)

    assert [[wire]] =
             S.rows(c.db, "SELECT receipt FROM stream_attempts WHERE fence=$1", [initial.fence])

    assert wire == Receipt.to_map(initial)
  end

  test "unexpected fresh refusal retires the binding and cannot stage a later suffix", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)

    {:ok, owner, %{receipt: initial}} =
      AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)

    monitor = Process.monitor(owner)

    assert {:error, {:not_committed, :invalid_frame}} =
             AcquisitionIngress.call(owner, {:frame, IntegrationFixtures.frame(@max, 0)})

    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}

    assert [[wire]] =
             S.rows(c.db, "SELECT receipt FROM stream_attempts WHERE fence=$1", [initial.fence])

    assert wire == Receipt.to_map(initial)
  end

  test "gap identity and exact encoded slot are checked before an isolated immediate group", %{
    tmp_dir: root
  } do
    c = IntegrationFixtures.context(root)
    {bind, spec, _, _} = IntegrationFixtures.browser(c)

    {:ok, owner, %{receipt: initial}} =
      AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)

    socket = socket(c, bind, owner, initial)
    id = String.duplicate("a", 92)

    fields = %{
      "schema" => "medfabric.acquisition.v3",
      "type" => "gap",
      "binding" => socket.binding,
      "operation_id" => "mismatch",
      "id" => id,
      "first" => "0",
      "end" => "2",
      "first_sequence" => "0",
      "next_sequence" => "1",
      "irreversible" => true,
      "cause" => "source_loss"
    }

    assert {:stop, :normal, 1008, {:text, "acquisition_request_denied"}, _} =
             AcquisitionSocket.handle_in({CanonicalJSON.encode(fields), [opcode: :text]}, socket)

    operation_id = "gap-" <> id

    assert {:push, {:text, reply}, next} =
             AcquisitionSocket.handle_in(
               {CanonicalJSON.encode(%{fields | "operation_id" => operation_id}),
                [opcode: :text]},
               socket
             )

    message = JSON.decode!(reply)
    assert message["type"] == "durable" and message["operation_id"] == operation_id

    assert message["receipt"]["durable_sequence"] == "1" and
             message["receipt"]["durable_sample"] == "2"

    assert Credit.stats(next.ledger).outstanding_frames == 0
  end

  defp socket(context, bind, owner, receipt) do
    binding = %{
      "acquisition" => bind.id,
      "profile" => bind.profile,
      "generation" => to_string(bind.generation),
      "connection" => bind.connection,
      "stream" => "audio",
      "fence" => receipt.fence,
      "journal_id" => receipt.journal_id
    }

    ledger_binding =
      Map.merge(
        binding,
        Map.take(Map.from_struct(receipt), [
          :stream_id,
          :source_epoch,
          :descriptor_ref,
          :fence,
          :journal_id
        ])
      )

    {:ok, ledger} = Credit.new(ledger_binding, 32, 262_144)

    ledger = %{
      ledger
      | cursor: {receipt.durable_sequence, receipt.durable_sample},
        receipt: receipt
    }

    %{
      context: context,
      bind: bind,
      binding: binding,
      writer: owner,
      receipt: receipt,
      ledger: ledger,
      operation_id: "initial",
      operation_fingerprint: nil,
      max_frame_bytes: 0,
      max_payload_bytes: 0,
      max_pending_bytes: 0,
      max_pending_frames: 0
    }
  end
end
