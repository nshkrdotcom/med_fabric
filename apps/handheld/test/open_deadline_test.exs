defmodule MedFabric.Handheld.OpenDeadlineTest do
  use ExUnit.Case, async: true
  alias MedFabric.Handheld.{Session, Transport, Wire}

  test "one local cutoff is capped by request, authority and session allowances" do
    assert {:ok, -4_000} = Session.open_budget(20_000, 50_000, -10_000)
    assert {:ok, 1_500} = Session.open_budget(1_500, 50_000, 1_000)
    assert {:ok, 1_250} = Session.open_budget(20_000, 1_250, 1_000)
    assert {:error, :authority_expired} = Session.open_budget(1_000, 50_000, 1_000)
    assert {:error, :authority_expired} = Session.open_budget(nil, 50_000, 1_000)
    assert {:ok, 1} = Transport.remaining(-99, -100)
    assert {:error, :timeout} = Transport.remaining(-100, -100)
  end

  test "late reply and generation change cannot revive the expired local open" do
    hub = :ets.new(:open_authority, [:set])

    binding = %{
      "acquisition" => "acq",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "control"
    }

    reply = %{"type" => "admitted", "binding" => Map.put(binding, "connection", "stream")}
    :ets.insert(hub, {:authority, binding, 30_000})
    assert {:ok, 6_000} = Session.open_deadline(hub, binding, 50_000, 0)
    assert :ok = Session.validate_open_reply(hub, binding, 6_000, reply, 5_999)

    assert {:error, :open_deadline_elapsed} =
             Session.validate_open_reply(hub, binding, 6_000, reply, 6_000)

    :ets.insert(hub, {:authority, binding, 60_000})

    assert {:error, :open_deadline_elapsed} =
             Session.validate_open_reply(hub, binding, 6_000, reply, 6_001)

    :ets.insert(hub, {:authority, Map.put(binding, "generation", "2"), 60_000})

    assert {:error, :stale_open_reply} =
             Session.validate_open_reply(hub, binding, 6_000, reply, 5_999)

    :ets.delete(hub)
  end

  test "expired connect and send stop before touching transport" do
    expired = System.monotonic_time(:millisecond) - 1
    assert {:error, :timeout} = Transport.connect(%{}, "stream", expired)

    assert {:error, :timeout} =
             Transport.request_until({self(), make_ref()}, "open_stream", %{}, expired)

    refute_received {:ws_send, _, _}
  end

  test "wire revision and open message shape acquire no peer duration field" do
    {required, allowed} = Wire.specification().source["open_stream"]
    refute "open_ms" in required
    refute "open_ms" in allowed
    refute "admit_by" in allowed
    refute "deadline" in allowed
    refute "duration_ms" in allowed
    assert Wire.schema() == "medfabric.acquisition.v3"
  end
end
