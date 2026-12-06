# Run inside a verified detached consumer with MIX_ENV=prod mix run --no-start.
# Test sources are supplied explicitly; production modules must come from deps.
defmodule MedFabric.InstalledContracts do
  @moduledoc false

  def run([role | rest]) when role in ~w(exam handheld preview) do
    sdk = [
      {MedEx.SignalFormat, :validate, 1},
      {MedEx.SignalFormat, :from_stream, 1},
      {MedEx.SignalFormat, :bytes_per_value, 1},
      {MedEx.MeasurementEvent, :validate_observation, 1},
      {MedEx.RecordingPlan, :preflight, 1},
      {MedEx.Wire.FrameV1, :bind, 3},
      {MedEx.Storage.EffectiveUID, :resolve, 0},
      {MedEx.Storage.RootAuthority, :request, 2},
      {MedEx.Storage.RootAuthority, :check, 3},
      {MedEx.Storage.RootAuthority, :trusted_directory_stat?, 3},
      {MedEx.Storage.File, :read_verified_index, 4},
      {MedEx.Storage.File, :sync_directory, 1},
      {MedEx.Storage.File, :read_bounded_regular_file, 2}
    ]

    for {module, name, arity} <- sdk ++ required(role), do: exported!(module, name, arity)
    verify_retired!(role)
    verify_removed!(role)
    verify_installed_sources!(String.to_existing_atom("mf_" <> role))
    tests(role, rest)
    IO.puts("Installed #{role} contract and module origins verified")
  end

  def run(_), do: raise("Expected exam|handheld|preview [tests|enospc FABRIC_SOURCE]")

  defp verify_retired!(role) do
    retired_list =
      [
        {MedEx.StreamWriter, :preflight, 1},
        {MedEx.StreamSpec, :bytes_per_value, 1},
        {MedEx.Storage.File, :read_verified_index, 3}
      ] ++ retired(role)

    for {module, name, arity} <- retired_list do
      Code.ensure_loaded!(module)

      if function_exported?(module, name, arity),
        do: raise("Retired installed export #{inspect({module, name, arity})}")
    end
  end

  defp verify_removed!(role) do
    for module <- removed(role) do
      if Code.ensure_loaded?(module),
        do: raise("Removed module remains installed: #{inspect(module)}")
    end
  end

  defp verify_installed_sources!(app) do
    for package <- [:med_ex, app] do
      verify_package_modules!(package)
    end
  end

  defp verify_package_modules!(package) do
    load_package!(package)
    root = Path.expand("deps/#{package}") <> "/"
    ebin = Path.join([Mix.Project.build_path(), "lib", Atom.to_string(package), "ebin"])

    for module <- Application.spec(package, :modules) do
      Code.ensure_loaded!(module)
      beam = Path.join(ebin, Atom.to_string(module) <> ".beam")

      unless to_string(:code.which(module)) == beam,
        do: raise("Module loaded outside installed package: #{inspect(module)}")

      verify_module_source!(module, root)
    end
  end

  defp load_package!(package) do
    case Application.load(package) do
      :ok -> :ok
      {:error, {:already_loaded, ^package}} -> :ok
    end
  end

  defp verify_module_source!(module, root) do
    source =
      module.module_info(:compile) |> Keyword.fetch!(:source) |> to_string() |> Path.expand()

    # Postgrex.Types.define/3 stamps its generated BEAM with the generator file.
    valid? =
      if module == MedFabric.Store.Postgres.Types do
        source == Path.expand("deps/postgrex/lib/postgrex/type_module.ex")
      else
        String.starts_with?(source, root)
      end

    unless valid?,
      do: raise("Module compiled outside installed archive: #{inspect(module)}")
  end

  defp exported!(module, name, arity) do
    Code.ensure_loaded!(module)

    unless function_exported?(module, name, arity),
      do: raise("Missing installed export #{inspect({module, name, arity})}")
  end

  defp required("exam"),
    do: [
      {MedFabric.Store.Postgres, :write, 3},
      {MedFabric.Store.Postgres, :read, 3},
      {MedFabric.Store.AcquisitionSessions, :begin_settlement_work, 3},
      {MedFabric.Exam.DeviceRootLock, :acquire_playback, 3},
      {MedFabric.Exam.AcquisitionWorkflow, :with_segment, 9},
      {MedFabric.Exam.AcquisitionManifest, :run, 4},
      {MedFabric.Exam.AcquisitionManifest, :verify_inputs, 4},
      {MedFabric.Exam.AcquisitionManifest, :promoted, 6},
      {MedFabric.Store.AcquisitionSessions, :manifest, 6},
      {MedFabric.Store.AcquisitionSessions, :begin_verification, 4},
      {MedFabric.Store.AcquisitionSessions, :reserve_settlement_attempt, 3},
      {MedFabric.Store.AcquisitionSessions, :promote, 4}
    ]

  defp required("preview"), do: [{MedFabric.Preview.Feed, :media_quiescent, 3}]
  defp required("handheld"), do: []

  defp retired("exam"),
    do: [
      {MedFabric.Exam.DeviceRootLock, :control, 4},
      {MedFabric.Exam.DeviceRootLock, :sync_directory, 1},
      {MedFabric.Exam.AcquisitionWorkflow, :segment, 8},
      {MedFabric.Exam.AcquisitionWorkflow, :unregister, 1},
      {MedFabric.Exam.AcquisitionManifest, :run, 2},
      {MedFabric.Exam.AcquisitionManifest, :verify_inputs, 2},
      {MedFabric.Exam.AcquisitionManifest, :verify_inputs, 3},
      {MedFabric.Exam.AcquisitionManifest, :promoted, 5},
      {MedFabric.Store.AcquisitionSessions, :hash, 1},
      {MedFabric.Store.AcquisitionSessions, :manifest, 5},
      {MedFabric.Store.AcquisitionSessions, :begin_verification, 2},
      {MedFabric.Store.AcquisitionSessions, :reserve_settlement_attempt, 4},
      {MedFabric.Store.AcquisitionSessions, :promote, 3}
    ]

  defp retired("preview"), do: [{MedFabric.Preview.Feed, :media_quiescent, 2}]
  defp retired("handheld"), do: []

  defp removed("exam"), do: [MedFabric.Exam.EffectiveUID]
  defp removed("handheld"), do: [MedFabric.Handheld.EffectiveUID]
  defp removed("preview"), do: []

  defp tests(_, []), do: :ok

  defp tests("handheld", [mode, root]) when mode in ~w(tests enospc) do
    {:ok, _} = Application.ensure_all_started(:mf_handheld)
    ExUnit.start(autorun: false, exclude: if(mode == "tests", do: [enospc: true], else: []))
    pattern = if mode == "tests", do: "*_test.exs", else: "spool_enospc_test.exs"
    files = Path.wildcard(Path.join([Path.expand(root), "apps/handheld/test", pattern]))
    if files == [], do: raise("Missing installed Handheld behavioral suite")
    for file <- files, do: Code.require_file(file)
    result = ExUnit.run()
    unless result.total > 0 and result.failures == 0, do: System.halt(1)
  end

  defp tests(_, _), do: raise("Unsupported installed behavioral test selection")
end

MedFabric.InstalledContracts.run(System.argv())
