defmodule MedFabric.Exam.AcquisitionSocketReceiptTest do
  use ExUnit.Case, async: true
  alias MedEx.Receipt
  alias MedEx.Wire.Credit
  alias MedFabric.ExamWeb.AcquisitionSocket

  test "queued timer receipts cannot regress or refund credit after a synchronous reply" do
    {older, current, state} = socket()

    assert {:error, :receipt_rollback} = Receipt.observe(current, older)

    assert {:ok, ^state} =
             AcquisitionSocket.handle_info(
               {:acquisition_durable, "c", older},
               state
             )

    assert {:ok, ^state} =
             AcquisitionSocket.handle_info(
               {:acquisition_durable, "c", current},
               state
             )
  end

  test "queued receipt denial records the local cause without disclosing the fence" do
    {older, current, state} = socket()
    secret = "private-fence-for-diagnostics"
    invalid = %{older | fence: secret}
    assert {:error, cause} = Receipt.observe(invalid, current)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:stop, :normal, 1008, {:text, "acquisition_request_denied"}, ^state} =
                 AcquisitionSocket.handle_info({:acquisition_durable, "c", invalid}, state)
      end)

    assert log =~ "socket_deny_queued_receipt"
    assert log =~ Atom.to_string(cause)
    refute log =~ secret
  end

  test "only consistent receipts from the same connection can be superseded" do
    {older, current, state} = socket()
    invalid = %{older | fence: "different"}

    assert {:ok, ^state} =
             AcquisitionSocket.handle_info(
               {:acquisition_durable, "old", invalid},
               state
             )

    for receipt <- [
          invalid,
          %{older | durable_sequence: current.durable_sequence + 1},
          %{older | durable_sample: current.durable_sample + 1},
          %{older | journal_digest: current.journal_digest},
          %{current | journal_digest: older.journal_digest},
          %{
            current
            | journal_generation: 16,
              durable_sequence: 220,
              durable_sample: 211_200,
              journal_digest: String.duplicate("3", 64)
          }
        ] do
      assert {:stop, :normal, 1008, {:text, "acquisition_request_denied"}, returned} =
               AcquisitionSocket.handle_info(
                 {:acquisition_durable, "c", receipt},
                 state
               )

      assert returned.receipt == current
      assert returned.ledger == state.ledger
    end
  end

  defp socket do
    older = %Receipt{
      stream_id: "audio",
      source_epoch: 1,
      descriptor_ref: String.duplicate("0", 64),
      fence: "fence",
      journal_id: "journal",
      journal_generation: 14,
      journal_digest: String.duplicate("1", 64),
      durable_sequence: 217,
      durable_sample: 208_320
    }

    current = %{
      older
      | journal_generation: 15,
        journal_digest: String.duplicate("2", 64),
        durable_sequence: 218,
        durable_sample: 209_280
    }

    binding = Map.from_struct(current)
    {:ok, ledger} = Credit.new(binding, 16, 262_144)
    ledger = %{ledger | cursor: {218, 209_280}, receipt: current}

    {:ok, ledger, :new} =
      Credit.reserve(ledger, binding, %{
        id: "frame-218-209280",
        fingerprint: String.duplicate("4", 64),
        bytes: 1968,
        kind: :frame,
        first_sequence: 218,
        first_sample: 209_280,
        sequence: 219,
        sample: 210_240
      })

    {older, current,
     %{
       bind: %{connection: "c"},
       receipt: current,
       ledger: ledger,
       operation_id: nil,
       operation_fingerprint: nil
     }}
  end
end
