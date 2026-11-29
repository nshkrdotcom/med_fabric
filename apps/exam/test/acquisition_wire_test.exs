defmodule MedFabric.Exam.AcquisitionWireTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.AcquisitionWire, as: Wire
  @vectors Path.expand("../../../build_support/acquisition_vectors_v3.json", __DIR__)
  @sha "261cd30d8746a949f12dd858495bc728ff8156ee216704e8e94d384613513bae"

  test "shared canonical vectors constrain exactly the host encoder and source decoder" do
    bytes = File.read!(System.get_env("FABRIC_WIRE_VECTORS") || @vectors)
    assert MedEx.Serialization.sha256(bytes) == @sha

    for vector <- JSON.decode!(bytes)["cases"] do
      result =
        case vector["sender"] do
          "source" ->
            Wire.decode(vector["raw"])

          "host" ->
            if message = vector["message"],
              do: Wire.encode(message["type"], Map.drop(message, ["schema", "type"])),
              else: {:error, :raw_only_vector}
        end

      if vector["valid"] do
        assert match?({:ok, _}, result), vector["id"]
        {:ok, value} = result
        if vector["sender"] == "host", do: assert(value == vector["raw"], vector["id"])
      else
        assert match?({:error, _}, result), vector["id"]
      end
    end
  end

  test "both role inventories exactly match the sole Fabric schema" do
    schema =
      File.read!(Path.expand("../../../build_support/acquisition_v3.json", __DIR__))
      |> JSON.decode!()

    for role <- [:source, :host] do
      actual =
        Map.new(Wire.specification()[role], fn {type, {required, allowed}} ->
          {type, %{"required" => Enum.sort(required), "allowed" => Enum.sort(allowed)}}
        end)

      declared =
        Map.new(schema["roles"][to_string(role)], fn {type, fields} ->
          {type, Map.new(fields, fn {kind, names} -> {kind, Enum.sort(names)} end)}
        end)

      assert actual == declared
    end
  end

  test "role, byte limit, exact bindings and operation identity cannot be widened" do
    assert {:error, _} = Wire.decode(String.duplicate(" ", 16_385))
    assert {:error, _} = Wire.encode("checkpoint", %{})
    assert {:error, _} = Wire.decode(~s({"schema":"medfabric.acquisition.v3","type":"sealed"}))

    binding = %{
      "acquisition" => "a",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "c",
      "fence" => "f"
    }

    raw =
      MedEx.CanonicalJSON.encode(%{
        "schema" => Wire.schema(),
        "type" => "checkpoint",
        "binding" => binding,
        "operation_id" => "op"
      })

    assert {:error, :invalid_message} = Wire.decode(raw)
  end
end
