Code.require_file("../test/support/integration_fixtures.exs", __DIR__)

defmodule MedFabric.Exam.NativeScopeTest do
  # Uses the fixture's fixed Root/Registry/Writers/PubSub process names.
  use ExUnit.Case, async: false

  alias MedFabric.Domain.Evidence
  alias MedFabric.Domain.Review
  alias MedFabric.Exam.DeliveryWorker
  alias MedFabric.Exam.IntegrationFixtures, as: F
  alias MedFabric.Store.AcquisitionSessions
  alias MedFabric.Store.Deliveries
  alias MedFabric.Store.Encounters
  alias MedFabric.Store.Records

  setup context, do: F.trusted_tmp(context)

  test "native manual acceptance is atomic, replayable after closure, and independent of destination",
       %{tmp_dir: root} do
    c = F.context(root)

    {:ok, evidence} =
      Evidence.pulse_rate(76, ~U[2026-11-24 12:00:00Z], "clinician")

    assert {:ok, "manual_one"} =
             Records.put_manual(c.db, "encounter", "manual_one", "clinician", evidence)

    assert {:error, :unauthorized} =
             Records.put_manual(c.db, "encounter", "manual_two", "patient", evidence)

    {:ok, source} = Records.manual(c.db, "encounter", "manual_one", "clinician")

    {:ok, plan} =
      Review.plan(
        source,
        "clinician",
        "review_one",
        %{"decision" => "accept"},
        ~U[2026-11-24 12:01:00Z]
      )

    tasks = for _ <- 1..2, do: Task.async(fn -> Records.accept_plan(c.db, plan) end)
    [first, second] = Enum.map(tasks, &Task.await(&1, 10_000))
    assert first == second
    assert {:ok, %{observations: [id]}} = first

    assert {:ok, %{status: "pending", destination: nil, resource: nil, identifier_value: ^id}} =
             Deliveries.get(c.db, id)

    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM reviews", [])
    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM observations", [])
    assert {:ok, "blocked"} = DeliveryWorker.run(c, id) |> normalize_blocked(c, id)
    assert {:ok, :ok} = Encounters.close(c.db, "encounter", "clinician")
    assert ^first = Records.accept_plan(c.db, plan)

    {:ok, other} =
      Review.plan(
        source,
        "clinician",
        "new_request",
        %{"decision" => "accept"},
        DateTime.utc_now()
      )

    assert ^first = Records.accept_plan(c.db, other)
    assert {:ok, %{status: "blocked"}} = Deliveries.get(c.db, id)

    assert {:ok, %{observations: [^id], actor: "clinician", choice: _}} =
             Records.review_for_source(
               c.db,
               "encounter",
               "clinician",
               :manual,
               "manual_one",
               source.digest
             )

    assert {:ok, :missing} =
             Records.review_for_source(
               c.db,
               "encounter",
               "clinician",
               :manual,
               "manual_one",
               MedEx.Serialization.sha256("other source")
             )

    assert {:error, :unauthorized} =
             Records.review_for_source(
               c.db,
               "encounter",
               "patient",
               :manual,
               "manual_one",
               source.digest
             )
  end

  test "pulse retries retain the first time and reject changed intent", %{tmp_dir: root} do
    c = F.context(root)

    tasks =
      for _ <- 1..2,
          do:
            Task.async(fn ->
              Records.put_pulse(c.db, "encounter", "clinician", "pulse_request", 76)
            end)

    assert [{:ok, id}, {:ok, id}] = Enum.map(tasks, &Task.await(&1, 10_000))

    assert {:ok, %{id: ^id, evidence: body}} =
             Records.pulse_status(c.db, "encounter", "clinician", "pulse_request")

    assert {:error, :manual_request_conflict} =
             Records.put_pulse(c.db, "encounter", "clinician", "pulse_request", 77)

    assert {:ok, ^id} = Records.put_pulse(c.db, "encounter", "clinician", "pulse_request", 76)

    assert {:ok, %{evidence: ^body}} =
             Records.pulse_status(c.db, "encounter", "clinician", "pulse_request")

    assert {:error, :unauthorized} =
             Records.pulse_status(c.db, "encounter", "patient", "pulse_request")

    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM manual_evidence", [])

    for {enc, clinician} <- [
          {"another_encounter", "clinician"},
          {"third_encounter", "other_clinician"}
        ] do
      assert {:ok, :ok} =
               Encounters.open(c.db, %{
                 "exam" => enc,
                 "patient_actor" => "patient",
                 "clinician_actor" => clinician
               })

      assert {:ok, scoped_id} = Records.put_pulse(c.db, enc, clinician, "pulse_request", 76)
      refute scoped_id == id

      assert {:ok, %{id: ^scoped_id, evidence: scoped_body}} =
               Records.pulse_status(c.db, enc, clinician, "pulse_request")

      assert {:ok, ^scoped_id} = Records.put_pulse(c.db, enc, clinician, "pulse_request", 76)

      assert {:ok, %{id: ^scoped_id, evidence: ^scoped_body}} =
               Records.pulse_status(c.db, enc, clinician, "pulse_request")
    end

    assert [[3, 3]] =
             AcquisitionSessions.rows(
               c.db,
               "SELECT count(*),count(DISTINCT id) FROM manual_evidence",
               []
             )
  end

  test "lost browser creation has own-scope status without page or secret authority", %{
    tmp_dir: root
  } do
    c = F.context(root)

    for session <- ["page_session", "reload_session"] do
      assert {:ok, :ok} =
               Encounters.browser_session(c.db, session, "encounter", "patient", :patient)
    end

    assert {:ok, %{acquisition: nil, active: false}} =
             AcquisitionSessions.browser_status(c.db, "encounter", "patient", "page_session")

    assert {:ok, created} =
             AcquisitionSessions.create_browser(
               c.db,
               "encounter",
               "patient",
               "page_session",
               "page",
               "create_request"
             )

    assert {:ok, ^created} =
             AcquisitionSessions.create_browser(
               c.db,
               "encounter",
               "patient",
               "page_session",
               "page",
               "create_request"
             )

    assert {:ok, status} =
             AcquisitionSessions.browser_status(c.db, "encounter", "patient", "reload_session")

    assert status == %{
             acquisition: created.acquisition,
             state: "reserved",
             disposition: nil,
             active: true,
             digest: nil,
             committed_prefixes: [],
             unsent_tail: "unknown"
           }

    assert {:error, :creation_conflict} =
             AcquisitionSessions.create_browser(
               c.db,
               "encounter",
               "patient",
               "reload_session",
               "new_page",
               "create_request"
             )

    assert {:error, :active_profile_busy} =
             AcquisitionSessions.create_browser(
               c.db,
               "encounter",
               "patient",
               "reload_session",
               "new_page",
               "other_request"
             )

    assert {:error, :session_expired} =
             AcquisitionSessions.browser_status(c.db, "encounter", "patient", "unknown_session")

    assert {:error, :unauthorized} =
             AcquisitionSessions.browser_status(c.db, "encounter", "clinician", "page_session")

    assert [[1]] = AcquisitionSessions.rows(c.db, "SELECT count(*) FROM browser_creations", [])
  end

  defp normalize_blocked(_, c, id) do
    {:ok, intent} = Deliveries.get(c.db, id)
    {:ok, intent.status}
  end

  test "manual evidence id cannot be reused across encounters even for identical body", %{
    tmp_dir: root
  } do
    c = F.context(root)

    {:ok, :ok} =
      Encounters.open(c.db, %{
        "exam" => "other",
        "patient_actor" => "other-patient",
        "clinician_actor" => "clinician"
      })

    {:ok, evidence} = Evidence.pulse_rate(0, DateTime.utc_now(), "clinician")
    assert {:ok, _} = Records.put_manual(c.db, "encounter", "same_id", "clinician", evidence)

    assert {:error, :manual_evidence_conflict} =
             Records.put_manual(c.db, "other", "same_id", "clinician", evidence)

    assert {:error, :unknown_evidence} = Records.manual(c.db, "other", "same_id", "clinician")
  end
end
