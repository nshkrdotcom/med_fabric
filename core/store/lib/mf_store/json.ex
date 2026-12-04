defmodule MedFabric.Store.JSON do
  @moduledoc "Postgrex JSONB codec preserving fractional quantities as exact Decimal values."
  def encode!(value), do: value |> encode_to_iodata!() |> IO.iodata_to_binary()
  def encode_to_iodata!(value), do: encode_value(value, &encode_value/2)

  def decode!(bytes) do
    case Elixir.JSON.decode(IO.iodata_to_binary(bytes), nil, float: &Decimal.new/1) do
      {value, nil, rest} ->
        if String.trim(rest) == "",
          do: value,
          else: raise(ArgumentError, "trailing JSONB content")

      {:error, reason} ->
        raise ArgumentError, "invalid JSONB: #{inspect(reason)}"
    end
  end

  defp encode_value(%Decimal{} = value, _encoder) do
    if Decimal.nan?(value) or Decimal.inf?(value),
      do: raise(ArgumentError, "nonfinite JSONB decimal")

    Decimal.to_string(value, :normal)
  end

  defp encode_value("", _encoder), do: "\"\""
  defp encode_value(value, _encoder) when is_binary(value), do: :json.encode_binary(value)
  defp encode_value([], _encoder), do: "[]"

  defp encode_value([head | tail], encoder) do
    first = IO.iodata_to_binary(encode_value(head, encoder))
    encode_list(tail, encoder, <<91, first::binary>>)
  end

  defp encode_value(value, encoder) when is_map(value) and not is_struct(value),
    do: :json.encode_map(value, encoder)

  defp encode_value(nil, _encoder), do: "null"
  defp encode_value(true, _encoder), do: "true"
  defp encode_value(false, _encoder), do: "false"
  defp encode_value(value, _encoder) when is_integer(value), do: Integer.to_string(value)
  defp encode_value(value, _encoder) when is_float(value), do: :json.encode_float(value)
  defp encode_value(value, encoder), do: Elixir.JSON.protocol_encode(value, encoder)

  defp encode_list([], _encoder, acc), do: <<acc::binary, 93>>

  defp encode_list(["" | tail], encoder, acc),
    do: encode_list(tail, encoder, <<acc::binary, ",\"\"">>)

  defp encode_list([head | tail], encoder, acc) do
    part = IO.iodata_to_binary(encode_value(head, encoder))
    encode_list(tail, encoder, <<acc::binary, 44, part::binary>>)
  end
end
