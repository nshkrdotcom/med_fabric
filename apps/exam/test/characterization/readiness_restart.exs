# Run from the selected source tree's apps/exam directory, on the pinned
# baseline first and then the candidate, with its own resolved dependencies:
# DATABASE_URL=... mix run --no-start /candidate/apps/exam/test/characterization/readiness_restart.exs
# This uses the selected tree's fixtures and real Application implementation.
Code.require_file(Path.join(File.cwd!(), "integration/support/fixtures.exs"))
Code.require_file("../../integration/support/source_barrier.exs", __DIR__)
ExUnit.start()

defmodule MedFabric.Exam.ReadinessRestartCharacterization do
  use ExUnit.Case, async: false
  alias MedFabric.Exam.SourceBarrier
  alias MedFabric.ExamWeb.Endpoint
  alias MedFabric.Store.Postgres

  setup context do
    %{tmp_dir: root} = MedFabric.Exam.IntegrationFixtures.trusted_tmp(context)
    {:ok, _} = Application.ensure_all_started(:mf_exam)
    url = System.fetch_env!("DATABASE_URL")
    database = "mf_readiness_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    {:ok, admin} = Postgres.start_link(url: url)
    Postgrex.query!(admin, "CREATE DATABASE " <> database, [])
    GenServer.stop(admin)
    previous = Application.get_env(:mf_exam, :lab)
    :ok = Application.stop(:mf_exam)
    on_exit(fn ->
      Application.stop(:mf_exam)
      if is_nil(previous), do: Application.delete_env(:mf_exam, :lab),
        else: Application.put_env(:mf_exam, :lab, previous)
      {:ok, cleanup} = Postgres.start_link(url: url)
      Postgrex.query!(cleanup, "DROP DATABASE " <> database <> " WITH (FORCE)", [])
      GenServer.stop(cleanup)
      {:ok, _} = Application.ensure_all_started(:mf_exam)
    end)
    Application.put_env(:mf_exam, :lab, %{
      artifact_dir: root, deployment_uuid: "00000000-0000-4000-8000-000000000002",
      database_url: URI.to_string(%{URI.parse(url) | path: "/" <> database}),
      encounters: %{"encounter" => %{"exam" => "encounter",
        "patient_actor" => "patient", "clinician_actor" => "clinician"}}
    })
    {:ok, _} = Application.ensure_all_started(:mf_exam)
    %{root_owner: Process.whereis(MedFabric.Exam.RootOwner)}
  end

  test "actual database restart reruns schema and recovery before endpoint readiness", c do
    module = MedFabric.Exam.Application
    supervisor = Process.whereis(MedFabric.Exam.Supervisor)
    needle = ":ok = AcquisitionManifest.recover(Exam.context())"
    replacement = ":ok = MedFabric.Exam.SourceBarrier.pause(:recovery_ready, AcquisitionManifest.recover(Exam.context()))"
    SourceBarrier.with_source(module, [{needle, replacement}], fn ->
      SourceBarrier.arm(:recovery_ready, supervisor)
      :erlang.trace_pattern({module, :schema, 0}, true, [:local])
      :erlang.trace(supervisor, true, [:call, {:tracer, self()}])
      try do
        endpoint = Process.whereis(Endpoint)
        monitor = Process.monitor(endpoint)
        Process.exit(Process.whereis(MedFabric.Exam.Database), :kill)
        assert_receive {:DOWN, ^monitor, :process, ^endpoint, _}, 10_000
        assert_receive {:trace, ^supervisor, :call, {^module, :schema, []}}, 2_000
        assert_receive {:fabric_barrier, ^supervisor, :recovery_ready, token, :ok}, 5_000
        assert Process.whereis(Endpoint) == nil
        assert Process.whereis(MedFabric.Exam.AcquisitionFinalizer) == nil
        send(supervisor, {:fabric_continue, token})
        await_endpoint(endpoint, System.monotonic_time(:millisecond) + 10_000)
        assert Process.alive?(c.root_owner)
        IO.puts("READINESS_CHARACTERIZATION observed schema -> recovery -> endpoint after real database death")
      after
        :erlang.trace_pattern({module, :schema, 0}, false, [:local])
        :erlang.trace(supervisor, false, [:call])
      end
    end)
  end

  defp await_endpoint(previous, deadline) do
    current = Process.whereis(Endpoint)
    cond do
      is_pid(current) and current != previous -> :ok
      System.monotonic_time(:millisecond) >= deadline -> flunk("endpoint did not recover")
      true ->
        receive do after 10 -> :ok end
        await_endpoint(previous, deadline)
    end
  end
end
