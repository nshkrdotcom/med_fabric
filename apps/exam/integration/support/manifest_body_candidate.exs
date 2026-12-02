Code.require_file("source_barrier.exs", __DIR__)

defmodule MedFabric.Exam.ManifestBodyCandidate do
  @moduledoc false
  alias MedFabric.Exam.SourceBarrier
  alias MedFabric.Store.AcquisitionSessions

  # A12 requires PG18 cost and maximum-legal-body evidence before this
  # replacement may become production. Compile the exact proposed query only
  # within a separately identified test build; no alternate product API exists.
  def with_query(run) do
    SourceBarrier.with_source(AcquisitionSessions, [
      {"  def manifest(db, enc, id, actor, digest) do",
       "  def manifest(db, enc, id, actor, digest, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do"},
      {"SELECT body FROM acquisition_manifests WHERE encounter_id=$1 AND acquisition_id=$2 AND digest=$3",
       "SELECT body FROM acquisition_manifests WHERE encounter_id=$1 AND acquisition_id=$2 AND digest=$3 AND octet_length(body::text) <= $4"},
      {"               [enc, id, digest]\n",
       "               [enc, id, digest, max_bytes]\n"},
      {"  def list(db, enc, actor) do",
       "  def manifest(_, _, _, _, _, _), do: {:error, :unverified_manifest}\n\n  def list(db, enc, actor) do"}
    ], run)
  end
end
