defmodule MedFabric.Exam.DestinationAuditTest do
  use ExUnit.Case, async: false
  alias MedEx.{CanonicalJSON, Serialization}
  alias MedFabric.Exam.DestinationAudit

  setup do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    destination = "https://qualified.example.invalid/fhir"
    before = Application.fetch_env(:mf_exam, :destination_audit_authorities)

    Application.put_env(:mf_exam, :destination_audit_authorities, %{
      destination => %{public_key: public, qualification_ref: "qualified-audit-v1"}
    })

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:mf_exam, :destination_audit_authorities, value)
        :error -> Application.delete_env(:mf_exam, :destination_audit_authorities)
      end
    end)

    delivery = %{
      id: "delivery",
      destination: destination,
      observation: "observation",
      identifier_system: "urn:fixture",
      identifier_value: "exact-value",
      resource_bytes: "fixture pinned bytes",
      fingerprint: Serialization.sha256("fixture pinned bytes")
    }

    statement = %{
      "format" => "medfabric.destination-audit.v1",
      "qualification_ref" => "qualified-audit-v1",
      "delivery_id" => delivery.id,
      "destination" => destination,
      "observation" => delivery.observation,
      "identifier_system" => delivery.identifier_system,
      "identifier_value" => delivery.identifier_value,
      "fingerprint" => delivery.fingerprint,
      "attempt_id" => "attempt",
      "token" => "claim-token",
      "result_ordinal" => "3",
      "history_ordinal" => "3",
      "outcome" => "matched",
      "remote_ref" => "Observation/exact",
      "audit_ref" => "audit-fixture",
      "finality" => "committed_no_late_effect",
      "remote_count" => "1"
    }

    %{delivery: delivery, statement: statement, private: private}
  end

  defp evidence(statement, private) do
    bytes = CanonicalJSON.encode(statement)

    sig =
      :crypto.sign(:eddsa, :none, "medfabric.destination-audit.v1\n" <> bytes, [private, :ed25519])

    %{"statement" => Base.encode64(bytes), "signature" => Base.encode64(sig)}
  end

  test "a qualified final unique committed effect binds exact identity and bytes", c do
    assert DestinationAudit.qualified?(c.delivery.destination)

    assert {:ok, proof} =
             DestinationAudit.verify(c.delivery, "attempt", evidence(c.statement, c.private))

    assert proof["outcome"] == "matched"
    assert proof["remote_ref"] == "Observation/exact"
    assert proof["history_ordinal"] == 3
    assert proof["result_ordinal"] == 3
    assert proof["token"] == "claim-token"
    assert MedEx.ContractRules.digest?(proof["evidence_digest"])

    for {key, value} <- [
          {"destination", "https://other.invalid/fhir"},
          {"observation", "other"},
          {"delivery_id", "other"},
          {"identifier_system", "urn:other"},
          {"identifier_value", "other"},
          {"fingerprint", String.duplicate("0", 64)},
          {"attempt_id", "other"},
          {"qualification_ref", "other"},
          {"finality", "get_match"},
          {"remote_count", "2"},
          {"history_ordinal", "2"},
          {"result_ordinal", "03"},
          {"history_ordinal", "9223372036854775808"},
          {"extra", true}
        ] do
      assert {:error, :settlement_proof_unavailable} =
               DestinationAudit.verify(
                 c.delivery,
                 "attempt",
                 evidence(Map.put(c.statement, key, value), c.private)
               )
    end

    assert {:error, :settlement_proof_unavailable} =
             DestinationAudit.verify(
               %{c.delivery | resource_bytes: "changed"},
               "attempt",
               evidence(c.statement, c.private)
             )
  end

  test "positive final noncommit is distinct from missing resource and a forged signature", c do
    statement =
      Map.merge(c.statement, %{
        "outcome" => "noncommitted",
        "finality" => "noncommit_final",
        "remote_count" => "0",
        "remote_ref" => nil
      })

    assert {:ok, %{"outcome" => "noncommitted", "remote_ref" => nil}} =
             DestinationAudit.verify(c.delivery, "attempt", evidence(statement, c.private))

    assert {:error, :settlement_proof_unavailable} =
             DestinationAudit.verify(
               c.delivery,
               "attempt",
               evidence(Map.put(statement, "finality", "get_empty"), c.private)
             )

    {_, attacker} = :crypto.generate_key(:eddsa, :ed25519)

    assert {:error, :settlement_proof_unavailable} =
             DestinationAudit.verify(c.delivery, "attempt", evidence(statement, attacker))

    assert {:error, :settlement_proof_unavailable} =
             DestinationAudit.verify(c.delivery, "attempt", %{"verified" => true})

    refute DestinationAudit.qualified?("https://other.invalid/fhir")
  end
end
