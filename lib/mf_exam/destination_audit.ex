defmodule MedFabric.Exam.DestinationAudit do
  @moduledoc """
  Verify an independently qualified destination audit authority's signed final
  disposition. Ordinary FHIR GET responses and unsigned operator assertions
  cannot authorize settlement. Trust anchors belong to deployment configuration.
  """
  alias MedEx.{CanonicalJSON, Serialization}

  @domain "medfabric.destination-audit.v1\n"
  @max_statement 16_384
  @bindings ~w(delivery_id destination observation identifier_system identifier_value fingerprint attempt_id)
  @proof_fields @bindings ++ ~w(token result_ordinal history_ordinal outcome remote_ref audit_ref)
  @statement_fields @proof_fields ++ ~w(format qualification_ref finality remote_count)

  def qualified?(destination), do: match?({:ok, _, _}, trust(destination))

  def verify(delivery, attempt_id, %{"statement" => encoded, "signature" => signature} = evidence)
      when map_size(evidence) == 2 and is_binary(encoded) and is_binary(signature) and
             byte_size(encoded) <= 22_000 and byte_size(signature) == 88 do
    with {:ok, key, qualification} <- trust(delivery.destination),
         {:ok, bytes} <- signed_bytes(encoded, signature, key),
         {:ok, statement} <-
           CanonicalJSON.decode(bytes, CanonicalJSON.limits(@max_statement, 128)),
         true <-
           is_map(statement) and Enum.sort(Map.keys(statement)) == Enum.sort(@statement_fields),
         true <- CanonicalJSON.encode(statement) == bytes,
         true <- statement["format"] == "medfabric.destination-audit.v1",
         true <- statement["qualification_ref"] == qualification,
         true <- Map.take(statement, @bindings) == bindings(delivery, attempt_id),
         true <-
           is_binary(delivery.resource_bytes) and
             Serialization.sha256(delivery.resource_bytes) == delivery.fingerprint,
         true <- finality?(statement),
         true <- text?(statement["token"]) and text?(statement["audit_ref"]),
         {:ok, result} <- ordinal(statement["result_ordinal"]),
         {:ok, history} <- ordinal(statement["history_ordinal"]),
         true <- history >= result do
      proof =
        statement
        |> Map.take(@proof_fields)
        |> Map.merge(%{
          "result_ordinal" => result,
          "history_ordinal" => history,
          "evidence_digest" => Serialization.sha256(@domain <> bytes)
        })

      {:ok, proof}
    else
      _ -> {:error, :settlement_proof_unavailable}
    end
  rescue
    _ -> {:error, :settlement_proof_unavailable}
  catch
    _, _ -> {:error, :settlement_proof_unavailable}
  end

  def verify(_, _, _), do: {:error, :settlement_proof_unavailable}

  defp signed_bytes(encoded, signature, key) do
    with {:ok, bytes} <- Base.decode64(encoded),
         true <- byte_size(bytes) in 1..@max_statement and Base.encode64(bytes) == encoded,
         {:ok, sig} <- Base.decode64(signature),
         true <- byte_size(sig) == 64 and Base.encode64(sig) == signature,
         true <- :crypto.verify(:eddsa, :none, @domain <> bytes, sig, [key, :ed25519]) do
      {:ok, bytes}
    else
      _ -> {:error, :invalid_audit_signature}
    end
  end

  defp trust(destination) when is_binary(destination) do
    case Application.get_env(:mf_exam, :destination_audit_authorities, %{})[destination] do
      %{public_key: key, qualification_ref: ref}
      when is_binary(key) and byte_size(key) == 32 and is_binary(ref) and byte_size(ref) in 1..256 ->
        {:ok, key, ref}

      _ ->
        {:error, :unqualified_audit_authority}
    end
  end

  defp trust(_), do: {:error, :unqualified_audit_authority}

  defp bindings(d, attempt_id) do
    %{
      "delivery_id" => d.id,
      "destination" => d.destination,
      "observation" => d.observation,
      "identifier_system" => d.identifier_system,
      "identifier_value" => d.identifier_value,
      "fingerprint" => d.fingerprint,
      "attempt_id" => attempt_id
    }
  end

  defp finality?(%{
         "outcome" => "matched",
         "finality" => "committed_no_late_effect",
         "remote_count" => "1",
         "remote_ref" => ref
       }),
       do: text?(ref)

  defp finality?(%{
         "outcome" => "noncommitted",
         "finality" => "noncommit_final",
         "remote_count" => "0",
         "remote_ref" => nil
       }),
       do: true

  defp finality?(_), do: false

  # MEJ1 signs strings; Store's locked history comparison uses integer ordinals.
  defp ordinal(value) when is_binary(value) and byte_size(value) in 1..19 do
    with {number, ""} when number in 1..9_223_372_036_854_775_807 <- Integer.parse(value),
         true <- Integer.to_string(number) == value do
      {:ok, number}
    else
      _ -> :error
    end
  end

  defp ordinal(_), do: :error

  defp text?(value), do: is_binary(value) and byte_size(value) in 1..1024
end
