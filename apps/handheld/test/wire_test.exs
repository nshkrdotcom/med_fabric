defmodule MedFabric.Handheld.WireTest do
  use ExUnit.Case, async: true
  alias MedFabric.Handheld.Wire
  @vectors Path.expand("../../exam/test/fixtures/acquisition_vectors_v3.json", __DIR__)
  @sha "261cd30d8746a949f12dd858495bc728ff8156ee216704e8e94d384613513bae"

  test "current shared vectors keep source encoding and host decoding directional" do
    bytes = File.read!(System.get_env("FABRIC_WIRE_VECTORS") || @vectors)
    assert MedEx.Serialization.sha256(bytes) == @sha

    for vector <- JSON.decode!(bytes)["cases"] do
      result =
        case vector["sender"] do
          "host" ->
            Wire.decode(vector["raw"])

          "source" ->
            if vector["message"] do
              message = vector["message"]
              Wire.encode(message["type"], Map.drop(message, ["schema", "type"]))
            else
              {:error, :inbound_duplicate_vector}
            end
        end

      if vector["valid"] do
        assert match?({:ok, _}, result), vector["id"]
        {:ok, value} = result
        if vector["sender"] == "source", do: assert(value == vector["raw"], vector["id"])
      else
        assert match?({:error, _}, result), vector["id"]
      end
    end
  end

  test "codec inventory is the declared current Fabric schema" do
    schema =
      File.read!(Path.expand("../../exam/test/fixtures/acquisition_v3.json", __DIR__))
      |> JSON.decode!()

    assert Enum.sort(Map.keys(Wire.specification().source)) ==
             Enum.sort(schema["source_messages"])

    assert Enum.sort(Map.keys(Wire.specification().host)) == Enum.sort(schema["host_messages"])

    for role <- [:source, :host] do
      actual =
        Wire.specification()[role]
        |> Map.new(fn {type, {required, allowed}} ->
          {type, %{"required" => Enum.sort(required), "allowed" => Enum.sort(allowed)}}
        end)

      declared =
        schema["roles"][to_string(role)]
        |> Map.new(fn {type, fields} ->
          {type, Map.new(fields, fn {kind, names} -> {kind, Enum.sort(names)} end)}
        end)

      assert actual == declared
    end

    assert {:error, _} = Wire.encode("accepted", %{})

    assert {:error, _} =
             Wire.decode(
               ~s({"schema":"medfabric.acquisition.v3","type":"checkpoint","binding":{},"operation_id":"op"})
             )
  end

  test "typed optional reply fields cannot fall through generic bounded JSON" do
    cases =
      File.read!(System.get_env("FABRIC_WIRE_VECTORS") || @vectors)
      |> JSON.decode!()
      |> Map.fetch!("cases")

    admitted = Enum.find(cases, &(&1["id"] == "host_admitted"))["raw"]

    for {field, value} <- [
          {"descriptors", nil},
          {"descriptors", []},
          {"handoff", nil},
          {"handoff", "unchecked"}
        ] do
      raw =
        String.replace(
          admitted,
          ~s("lease":),
          JSON.encode!(field) <> ":" <> JSON.encode!(value) <> ~s(,"lease":)
        )

      assert {:error, _} = Wire.decode(raw)
    end
  end
end
