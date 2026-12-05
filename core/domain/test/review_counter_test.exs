defmodule MedFabric.Domain.ReviewCounterTest do
  use ExUnit.Case, async: true
  alias MedFabric.Domain.Review

  test "receipt and sample coordinates cover the full canonical uint64 domain" do
    for n <- [0, 9_223_372_036_854_775_807, 9_223_372_036_854_775_808,
              18_446_744_073_709_551_615] do
      assert {:ok, ^n} = Review.counter(Integer.to_string(n))
    end

    for invalid <- ["18446744073709551616", "-1", "00", "01", "+1", "1.0", 1, nil] do
      assert {:error, :invalid_counter} = Review.counter(invalid)
    end
  end
end
