defmodule MedFabric.Exam.ChunkReclamationPolicyTest do
  use ExUnit.Case, async: true
  alias MedFabric.Exam.ChunkReclamation

  test "durable receipts, sealed indexes, uncertainty, frozen and promoted inputs are pins" do
    attempts = [
      attempt("abandoned"),
      %{attempt("disconnected") | receipt: %{"durable_sample" => "2"}},
      %{attempt("sealed") | index: %{"schema" => "medex.stream-index.v4"}},
      %{attempt("indexed") | index_digest: String.duplicate("a", 64)},
      %{attempt("unknown") | state: "unknown"},
      %{attempt("active") | state: "open"},
      %{attempt("reserved") | state: "reserved"},
      %{attempt("frozen") | acquisition: "frozen-acquisition"},
      %{attempt("promoted") | acquisition: "promoted-acquisition"},
      attempt("ancestor")
    ]

    catalog = %{
      attempts: attempts,
      frozen: [%{acquisition: "frozen-acquisition"}],
      manifests: [%{acquisition: "promoted-acquisition"}]
    }

    pins = ChunkReclamation.pins(catalog, MapSet.new(["ancestor"]))

    assert MapSet.equal?(
             pins,
             MapSet.new(~w(disconnected sealed indexed unknown active frozen promoted ancestor))
           )

    assert Enum.map(ChunkReclamation.candidates(catalog, pins), & &1.fence) == ["abandoned"]
  end

  defp attempt(fence),
    do: %{
      acquisition: "a",
      fence: fence,
      state: "quiescent",
      receipt: nil,
      index: nil,
      index_digest: nil
    }
end
