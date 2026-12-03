Code.require_file("archive_registry.exs", Path.expand("../build_support", __DIR__))

defmodule MedFabric.DetachedArtifacts do
  @moduledoc false
  import Bitwise
  alias MedEx.Build.ArchiveRegistry

  @family ~w(med_ex med_ex_opus med_ex_rtc mf_exam mf_handheld mf_preview)
  @private ~w(med_core med_capture med_ex_maintainer mf_domain mf_store mf_interop med_fabric_workspace weld mix_workspace_ops blitz)
  @roles %{
    "base" => ["med_ex"],
    "opus" => ["med_ex_opus"],
    "rtc" => ["med_ex_rtc"],
    "sdk" => ~w(med_ex med_ex_opus med_ex_rtc),
    "exam" => ~w(med_ex mf_exam),
    "handheld" => ~w(med_ex mf_handheld),
    "preview" => ~w(med_ex med_ex_opus med_ex_rtc mf_preview),
    "combined" => @family
  }

  def main([
        "with_registry",
        matrix_path,
        manifest_path,
        expected_path,
        evidence,
        locks_path,
        "--",
        program | args
      ]) do
    evidence = Path.expand(evidence)
    repository = Path.expand("..", __DIR__)

    ensure!(
      evidence != repository and not String.starts_with?(evidence, repository <> "/"),
      "Registry evidence must be outside the source checkout"
    )

    ensure!(
      Path.type(evidence) == :absolute and File.lstat(evidence) == {:error, :enoent},
      "Registry evidence directory must be new"
    )

    File.mkdir!(evidence)
    File.chmod!(evidence, 0o700)
    stage = Path.join(evidence, "registry-work")
    File.mkdir!(stage)
    File.chmod!(stage, 0o700)

    try do
      inputs = inputs!(matrix_path, manifest_path, evidence, read_json!(expected_path))
      File.write!(Path.join(evidence, "verified-inputs.json"), JSON.encode!(inputs), [:exclusive])
      supplied = read_json!(locks_path)

      ensure!(
        is_list(supplied) and Enum.all?(supplied, &is_binary/1),
        "Expected selected lock path list"
      )

      released =
        for {_name, entry} <- read_json!(manifest_path)["packages"],
            entry["origin"] == "released",
            do: input_path!(entry["released_lock"], Path.dirname(Path.expand(manifest_path)))

      locks = Enum.uniq(supplied ++ released)

      packages = ArchiveRegistry.locked_registry_packages!(locks, inputs["expected_keys"])

      archives =
        Map.new(inputs["packages"], fn {name, entry} ->
          {name,
           %{
             archive: entry["archive"],
             sha256: entry["sha256"],
             registry_name: "#{name}-#{entry["version"]}.tar"
           }}
        end)

      ctx = %{
        stage: stage,
        evidence: evidence,
        hex_home: Path.join(stage, "official-hex"),
        optimized: false
      }

      ArchiveRegistry.run!(ctx, archives, packages, fn env, _archives, url ->
        File.write!(Path.join(evidence, "registry.json"), JSON.encode!(registry!(inputs, url)), [
          :exclusive
        ])

        {_, status} =
          System.cmd(program, args,
            env: env,
            stderr_to_stdout: true,
            into: IO.stream(:stdio, :line)
          )

        File.write!(
          Path.join(evidence, "command.json"),
          JSON.encode!(%{command: [program | args], exit: status}),
          [:exclusive]
        )

        ensure!(status == 0, "Selected registry command failed (exit #{status})")
      end)
    after
      File.rm_rf!(stage)
    end
  end

  def main(["expectations", matrix_path, plan_path, repos_path, released_path, output]) do
    matrix = read_json!(matrix_path)
    plan = read_json!(plan_path)
    repos = read_json!(repos_path)
    released = if released_path == "-", do: %{}, else: read_json!(released_path)
    released = Map.get(released, "expectations", released)
    packages = Map.new(matrix["packages"], &{&1["name"], &1})

    entries =
      Map.new(plan["expected_keys"], fn name ->
        {name, resolve_expectation_entry!(name, released[name], released_path, packages, repos)}
      end)

    result = %{
      "schema" => "medfabric.release_expectations.v1",
      "selection" => Map.put(plan["selection"], "repository", plan["repository"]),
      "expected_keys" => plan["expected_keys"],
      "packages" => entries
    }

    verify_expectations!(result, packages)
    File.write!(output, JSON.encode!(result), [:exclusive])
  end

  def main(["inputs", matrix_path, manifest_path, expected_path, output]) do
    result = inputs!(matrix_path, manifest_path, Path.dirname(output), read_json!(expected_path))
    File.write!(output, JSON.encode!(result), [:exclusive])
  end

  def main(["installed", inputs_path, consumer, role, output]) do
    result = installed!(read_json!(inputs_path), consumer, role)
    File.write!(output, JSON.encode!(result), [:exclusive])
  end

  def main(["registry", inputs_path, url, output]) do
    result = registry!(read_json!(inputs_path), url)
    File.write!(output, JSON.encode!(result), [:exclusive])
  end

  def main(_),
    do:
      raise(
        "Use inputs MATRIX MANIFEST EXPECTATIONS OUTPUT, installed INPUTS CONSUMER ROLE OUTPUT, or with_registry MATRIX MANIFEST EXPECTATIONS NEW_EVIDENCE LOCKS_JSON -- COMMAND ..."
      )

  def inputs!(matrix_path, manifest_path, work, expected) do
    matrix = read_json!(matrix_path)
    manifest = read_json!(manifest_path)
    entries = Map.fetch!(manifest, "packages")

    ensure!(
      manifest["schema"] == "medfabric.detached_inputs.v3" and
        Enum.sort(Map.keys(manifest)) ==
          Enum.sort(~w(schema registry selection expected_keys packages)),
      "Invalid detached artifact manifest schema"
    )

    ensure!(
      manifest["registry"] in ["candidate", "official"],
      "Declare candidate or official registry evidence"
    )

    ensure!(
      is_map(entries) and Enum.sort(Map.keys(entries)) == Enum.sort(expected["expected_keys"]) and
        manifest["expected_keys"] == expected["expected_keys"] and
        manifest["selection"] == expected["selection"],
      "Archive keys and selection must match the independently resolved closure"
    )

    versions = Map.new(matrix["packages"], &{&1["name"], &1})
    ensure!(Enum.sort(Map.keys(versions)) == Enum.sort(@family), "Invalid release matrix")
    directory = Path.dirname(Path.expand(manifest_path))

    verify_expectations!(expected, versions)

    packages =
      Map.new(expected["expected_keys"], fn name ->
        verify_origin!(
          name,
          Map.fetch!(entries, name),
          Map.fetch!(expected["packages"], name),
          directory
        )

        verified_package!(name, entries, versions, directory, work)
      end)

    %{
      "schema" => "medfabric.detached_verified.v3",
      "registry" => manifest["registry"],
      "selection" => expected["selection"],
      "expected_keys" => expected["expected_keys"],
      "expectations_sha256" => sha(JSON.encode!(expected)),
      "manifest_sha256" => sha(File.read!(manifest_path)),
      "packages" => packages
    }
  end

  defp verified_package!(name, entries, versions, directory, work) do
    entry = Map.fetch!(entries, name)
    declaration = Map.fetch!(versions, name)

    allowed =
      if declaration["build"] == "weld",
        do: ~w(archive sha256 source_revision build prepared_release origin version requirement),
        else: ~w(archive sha256 source_revision build origin version requirement)

    allowed =
      if entry["origin"] == "released",
        do: allowed ++ ~w(released_lock release_evidence),
        else: allowed

    ensure!(
      is_map(entry) and Enum.sort(Map.keys(entry)) == Enum.sort(allowed),
      "Invalid artifact identity for #{name}"
    )

    ensure!(entry["origin"] in ~w(candidate released), "Unknown package origin")

    ensure!(
      entry["build"] == declaration["build"] and entry["version"] == declaration["version"] and
        entry["requirement"] == declaration["requirement"],
      "Wrong construction/version/requirement for #{name}"
    )

    ensure!(
      hex?(entry["sha256"], 64) and hex?(entry["source_revision"], 40),
      "Invalid archive/source digest for #{name}"
    )

    archive = input_path!(entry["archive"], directory)

    ensure!(
      sha(File.read!(archive)) == entry["sha256"],
      "Archive checksum differs for #{name}"
    )

    prepared = prepared_archive!(entry, declaration, name, archive, directory)

    {metadata, files} = archive!(archive, name, work)

    ensure!(
      metadata["name"] == name and metadata["app"] == name and
        metadata["version"] == declaration["version"],
      "Wrong Hex identity for #{name}"
    )

    requirements = requirements!(metadata["requirements"])
    verify_requirements!(name, requirements, versions)

    {name,
     %{
       "version" => declaration["version"],
       "origin" => entry["origin"],
       "requirement" => entry["requirement"],
       "archive" => archive,
       "sha256" => entry["sha256"],
       "source_revision" => entry["source_revision"],
       "build" => entry["build"],
       "prepared" => prepared,
       "requirements" => requirements,
       "files" => files
     }}
  end

  defp resolve_expectation_entry!(
         _name,
         %{"origin" => "released"} = approved,
         released_path,
         _,
         _
       ) do
    dir = Path.dirname(Path.expand(released_path))

    Enum.reduce(~w(public_key signature), approved, fn key, proof ->
      Map.update!(proof, key, &input_path!(&1, dir))
    end)
  end

  defp resolve_expectation_entry!(name, nil, _released_path, packages, repos) do
    declaration = Map.fetch!(packages, name)
    root = Map.fetch!(repos, declaration["repository"])
    {head, 0} = System.cmd("git", ["-C", root, "rev-parse", "HEAD"])
    {status, 0} = System.cmd("git", ["-C", root, "status", "--porcelain"])
    ensure!(String.trim(status) == "", "Candidate checkout is dirty")
    version_path = Path.join(declaration["path"], "VERSION")

    ensure!(
      String.trim(File.read!(Path.join(root, version_path))) == declaration["version"],
      "Candidate VERSION differs"
    )

    baseline = baseline_commit(declaration["repository"])

    {old, code} =
      System.cmd(
        "git",
        ["-C", root, "show", baseline <> ":" <> String.trim_leading(version_path, "./")],
        stderr_to_stdout: true
      )

    ensure!(
      code == 0 and String.trim(old) != declaration["version"],
      "Unchanged version #{name} requires its original released archive and authenticated provenance"
    )

    %{"origin" => "candidate", "source_revision" => String.trim(head)}
  end

  defp resolve_expectation_entry!(_, _, _, _, _),
    do: raise("Invalid independently approved release provenance")

  defp baseline_commit("med_ex"), do: "b55724ea3c48fe570e4e45bfe4eae954d70703c0"
  defp baseline_commit(_), do: "5e58c0a2a568a39ec9876dda03d13ce7bba5fc00"

  # The caller resolves scope and candidate commits before opening the report.
  # Released inputs carry a separately authenticated receipt and a real lock.
  defp verify_expectations!(expected, catalog) do
    ensure!(
      expected["schema"] == "medfabric.release_expectations.v1" and
        Enum.sort(Map.keys(expected)) == Enum.sort(~w(schema selection expected_keys packages)),
      "Missing independent release expectations"
    )

    names = selection_roots!(expected["selection"])
    closure = closure(names, catalog, MapSet.new()) |> MapSet.to_list() |> Enum.sort()

    ensure!(
      expected["expected_keys"] == closure and
        Enum.sort(Map.keys(expected["packages"])) == closure,
      "Independent expectations have the wrong package closure"
    )

    Enum.each(expected["packages"], fn {_name, entry} -> validate_expected_entry!(entry) end)
  end

  defp selection_roots!(selection) do
    ensure!(valid_selection_shape?(selection), "Invalid owning selection")
    owned = owned_packages(selection["repository"])
    ensure!(selection["all"] or selection["package"] in owned, "Invalid owning selection")
    resolve_selection_names(selection, owned)
  end

  defp valid_selection_shape?(selection) do
    is_map(selection) and
      Enum.sort(Map.keys(selection)) == Enum.sort(~w(repository all package)) and
      selection["repository"] in ~w(med_ex med_fabric) and
      is_boolean(selection["all"]) and
      valid_selection_target?(selection["all"], selection["package"])
  end

  defp valid_selection_target?(true, nil), do: true
  defp valid_selection_target?(false, pkg) when is_binary(pkg), do: true
  defp valid_selection_target?(_, _), do: false

  defp owned_packages("med_ex"), do: ~w(med_ex med_ex_opus med_ex_rtc)
  defp owned_packages(_), do: ~w(mf_exam mf_handheld mf_preview)

  defp resolve_selection_names(%{"all" => true, "repository" => "med_ex"}, owned), do: owned
  defp resolve_selection_names(%{"all" => true}, _owned), do: @family
  defp resolve_selection_names(%{"package" => package}, _owned), do: [package]

  defp validate_expected_entry!(entry) do
    keys =
      if entry["origin"] == "released",
        do:
          ~w(origin source_revision sha256 lock_sha256 release_evidence_sha256 public_key signature trusted_key_sha256),
        else: ~w(origin source_revision)

    ensure!(
      entry["origin"] in ~w(candidate released) and
        Enum.sort(Map.keys(entry)) == Enum.sort(keys) and
        hex?(entry["source_revision"], 40),
      "Malformed independent origin expectation"
    )

    if entry["origin"] == "released" do
      ensure!(
        Enum.all?(
          ~w(sha256 lock_sha256 release_evidence_sha256 trusted_key_sha256),
          &hex?(entry[&1], 64)
        ),
        "Malformed independent released digest"
      )
    end
  end

  defp closure([], _catalog, seen), do: seen

  defp closure([name | rest], catalog, seen) do
    if MapSet.member?(seen, name),
      do: closure(rest, catalog, seen),
      else:
        closure(
          Map.fetch!(catalog, name)["dependencies"] ++ rest,
          catalog,
          MapSet.put(seen, name)
        )
  end

  defp verify_origin!(name, entry, expected, directory) do
    ensure!(
      entry["origin"] == expected["origin"] and
        entry["source_revision"] == expected["source_revision"],
      "Package origin or frozen source differs for #{name}"
    )

    if entry["origin"] == "released" do
      verify_released_origin!(name, entry, expected, directory)
    else
      ensure!(
        expected["origin"] == "candidate" and hex?(expected["source_revision"], 40),
        "Missing candidate commit proof"
      )
    end
  end

  defp verify_released_origin!(name, entry, expected, directory) do
    ensure!(entry["sha256"] == expected["sha256"], "Released archive substitution for #{name}")
    verify_released_lock!(name, entry, expected, directory)
    verify_released_evidence!(name, entry, expected, directory)
  end

  defp verify_released_lock!(name, entry, expected, directory) do
    lock = input_path!(entry["released_lock"], directory)
    ensure!(sha(File.read!(lock)) == expected["lock_sha256"], "Released lock differs")
    opts = [file: lock, emit_warnings: false]
    ast = lock |> File.read!() |> Code.string_to_quoted!(opts)
    ensure!(Macro.quoted_literal?(ast), "Released lock must be literal")
    {locked, []} = Code.eval_quoted(ast, [], opts)
    app = String.to_existing_atom(name)

    case Map.fetch!(locked, app) do
      {:hex, ^app, version, _, _, _, "hexpm", digest} ->
        ensure!(
          version == entry["version"] and digest == entry["sha256"],
          "Released archive does not match official lock"
        )

      _ ->
        raise "Released input requires a genuine official Hex lock"
    end
  end

  defp verify_released_evidence!(name, entry, expected, directory) do
    evidence = input_path!(entry["release_evidence"], directory)

    ensure!(
      sha(File.read!(evidence)) == expected["release_evidence_sha256"],
      "Released source evidence differs"
    )

    public_key = input_path!(expected["public_key"], directory)
    signature = input_path!(expected["signature"], directory)

    ensure!(
      sha(File.read!(public_key)) == expected["trusted_key_sha256"],
      "Released evidence trust root differs"
    )

    {_, status} =
      System.cmd(
        "openssl",
        ["dgst", "-sha256", "-verify", public_key, "-signature", signature, evidence],
        stderr_to_stdout: true
      )

    ensure!(status == 0, "Unauthenticated released source evidence")
    receipt = read_json!(evidence)

    ensure!(
      receipt["package"] == name and receipt["version"] == entry["version"] and
        receipt["archive_sha256"] == entry["sha256"] and
        receipt["source_revision"] == entry["source_revision"],
      "Authenticated evidence does not identify this released archive"
    )
  end

  defp prepared_archive!(%{"build" => "weld"} = entry, declaration, name, archive, directory) do
    path = input_path!(entry["prepared_release"], directory)
    release = read_json!(path)
    verify_prepared!(release, name, declaration["version"], entry, archive)

    %{"identity" => release["bundle_id"], "release_sha256" => sha(File.read!(path))}
  end

  defp prepared_archive!(_, _, _, _, _), do: nil

  defp verify_prepared!(release, name, version, entry, archive) do
    ensure!(
      release["schema"] == "weld.bundle/2" and release["artifact"] == name and
        release["package"] == name and release["version"] == version and
        release["layout"] == if(name == "med_ex", do: "components", else: "flat") and
        hex?(release["bundle_id"], 64) and prepared_archive_matches?(release, entry, archive),
      "Prepared Weld identity does not own the exact #{name} archive"
    )
  end

  defp prepared_archive_matches?(release, entry, archive) do
    get_in(release, ["source", "commit"]) == entry["source_revision"] and
      release["archive_sha256"] == entry["sha256"] and
      get_in(release, ["files", "package"]) == %{
        "path" => "package.tar",
        "sha256" => entry["sha256"],
        "size" => File.stat!(archive).size
      }
  end

  defp verify_requirements!(name, requirements, versions) do
    ensure!(
      name != "med_ex" or map_size(requirements) == 0,
      "Base archive must have no runtime dependencies"
    )

    expected =
      case name do
        name when name in ["mf_exam", "mf_handheld"] -> ["med_ex"]
        "mf_preview" -> ~w(med_ex med_ex_opus med_ex_rtc)
        _ -> []
      end

    actual = Map.keys(requirements) |> Enum.filter(&(&1 in @family)) |> Enum.sort()
    ensure!(actual == Enum.sort(expected), "Wrong ecosystem dependency closure for #{name}")
    Enum.each(requirements, &verify_requirement!(name, &1, versions))
  end

  defp verify_requirement!(name, {dependency, options}, versions) do
    ensure!(
      dependency not in @private and options["repository"] in [nil, "hexpm"] and
        is_binary(options["requirement"]) and
        String.starts_with?(options["requirement"], "~> ") and
        Enum.all?(~w(path git github ref subdir override), &(not Map.has_key?(options, &1))),
      "Nonpublic or non-Hex requirement in #{name}"
    )

    if dependency in @family do
      ensure!(
        options["requirement"] == versions[dependency]["requirement"],
        "Unbounded or incorrect family requirement in #{name}"
      )
    end
  end

  def installed!(inputs, consumer, role) do
    expected = Map.fetch!(@roles, role)

    ensure!(
      Enum.all?(expected, &(&1 in inputs["expected_keys"])),
      "Role outside selected artifact closure"
    )

    path = Path.join(consumer, "mix.lock")
    opts = [file: path, emit_warnings: false]
    ast = path |> File.read!() |> Code.string_to_quoted!(opts)
    ensure!(Macro.quoted_literal?(ast), "Expected literal installed lock")
    {lock, []} = Code.eval_quoted(ast, [], opts)
    ensure!(is_map(lock), "Invalid installed lock")

    family =
      Map.keys(lock) |> Enum.map(&to_string/1) |> Enum.filter(&(&1 in @family)) |> Enum.sort()

    ensure!(family == Enum.sort(expected), "Unexpected installed family closure for #{role}")

    ensure!(
      Enum.all?(Map.keys(lock), &(to_string(&1) not in @private)),
      "Private/tooling package in installed lock"
    )

    packages =
      Map.new(expected, fn name ->
        package = inputs["packages"][name]
        app = String.to_existing_atom(name)

        case Map.fetch!(lock, app) do
          {:hex, ^app, version, _inner, _builders, _requirements, "hexpm", outer} ->
            ensure!(
              version == package["version"] and outer == package["sha256"],
              "Installed Hex checksum differs for #{name}"
            )

          _ ->
            raise "Expected an ordinary Hex installation for #{name}"
        end

        root = Path.join([consumer, "deps", name])

        ensure!(
          File.lstat!(root).type == :directory,
          "Installed package is not detached: #{name}"
        )

        for {relative, entry} <- package["files"] do
          path = Path.join(root, relative)

          ensure!(
            File.lstat!(path).type == :regular and File.stat!(path).size == entry["bytes"] and
              sha(File.read!(path)) == entry["sha256"] and
              band(File.stat!(path).mode, 0o111) == entry["executable"],
            "Installed file differs: #{name}/#{relative}"
          )
        end

        {name,
         Map.take(package, ~w(version sha256 source_revision build prepared origin requirement))}
      end)

    %{
      "role" => role,
      "packages" => packages,
      "lock_sha256" => sha(File.read!(Path.join(consumer, "mix.lock")))
    }
  end

  def registry!(inputs, url) do
    ensure!(
      is_binary(url) and byte_size(url) in 1..2048 and String.valid?(url) and
        not Regex.match?(~r/\s/u, url),
      "Invalid registry URL"
    )

    uri = URI.parse(url)

    host =
      if is_binary(uri.host),
        do: uri.host |> String.downcase() |> String.trim_trailing("."),
        else: ""

    ensure!(
      host != "" and uri.userinfo == nil and uri.query == nil and uri.fragment == nil,
      "Registry URL must not contain embedded credentials or query data"
    )

    verify_registry_origin!(inputs["registry"], url, uri.scheme, host)
    %{"kind" => inputs["registry"], "url" => url}
  end

  defp verify_registry_origin!("official", url, _, _) do
    ensure!(
      url == "https://repo.hex.pm",
      "Official proof requires the official Hex registry origin"
    )
  end

  defp verify_registry_origin!("candidate", _, scheme, host) do
    ensure!(
      host != "repo.hex.pm" and
        (scheme == "https" or (scheme == "http" and host in ["127.0.0.1", "localhost"])),
      "Candidate proof requires an explicitly configured signed registry"
    )
  end

  defp verify_registry_origin!(_, _, _, _), do: raise("Unknown registry proof kind")

  defp archive!(archive, name, work) do
    {:ok, outer} = :erl_tar.extract(String.to_charlist(archive), [:memory])
    outer = Map.new(outer, fn {path, bytes} -> {to_string(path), bytes} end)
    metadata_path = Path.join(work, "#{name}-metadata.config")
    File.write!(metadata_path, Map.fetch!(outer, "metadata.config"), [:exclusive])
    {:ok, metadata} = :file.consult(String.to_charlist(metadata_path))
    metadata = Map.new(metadata, fn {key, value} -> {to_string(key), value} end)
    gzip = Map.fetch!(outer, "contents.tar.gz")
    {:ok, table} = :erl_tar.table({:binary, gzip}, [:compressed, :verbose])

    modes =
      Map.new(table, fn {path, type, _bytes, _time, mode, _uid, _gid} ->
        relative = path |> to_string() |> String.trim_trailing("/")

        ensure!(
          type in [:regular, :directory] and safe_path?(relative),
          "Unsafe archived path in #{name}"
        )

        {relative, band(mode, 0o111)}
      end)

    ensure!(map_size(modes) == length(table), "Duplicate archived path in #{name}")
    {:ok, contents} = :erl_tar.extract({:binary, gzip}, [:compressed, :memory])

    files =
      Map.new(contents, fn {path, bytes} ->
        relative = to_string(path)
        ensure!(safe_path?(relative), "Unsafe archived file in #{name}")

        {relative,
         %{
           "bytes" => byte_size(bytes),
           "sha256" => sha(bytes),
           "executable" => Map.fetch!(modes, relative)
         }}
      end)

    ensure!(
      map_size(files) == length(contents) and Map.has_key?(files, "mix.exs"),
      "Duplicate or missing archived source in #{name}"
    )

    declared =
      metadata["files"] |> Enum.map(&(to_string(&1) |> String.trim_trailing("/"))) |> Enum.sort()

    # Hex lists recursively selected directories in metadata while the tar
    # can represent them solely by their contained files.
    archive_paths = Enum.reduce(Map.keys(modes), MapSet.new(), &include_parents/2)

    ensure!(
      length(Enum.uniq(declared)) == length(declared) and
        Enum.all?(declared, &MapSet.member?(archive_paths, &1)) and
        Enum.sort(Enum.filter(declared, &Map.has_key?(files, &1))) == Enum.sort(Map.keys(files)),
      "Hex package inventory differs for #{name}"
    )

    ensure!(not Map.has_key?(files, "mix.lock"), "Packaged source lock in #{name}")

    {metadata, files}
  end

  defp include_parents(".", paths), do: paths

  defp include_parents(path, paths) do
    if MapSet.member?(paths, path),
      do: paths,
      else: include_parents(Path.dirname(path), MapSet.put(paths, path))
  end

  defp requirements!(entries) do
    pairs =
      Enum.map(entries, fn
        {name, options} ->
          {to_string(name), Map.new(options, fn {k, v} -> {to_string(k), v} end)}

        options ->
          map = Map.new(options, fn {k, v} -> {to_string(k), v} end)
          {Map.fetch!(map, "name"), map}
      end)

    ensure!(map_size(Map.new(pairs)) == length(pairs), "Duplicate Hex requirement")
    Map.new(pairs)
  end

  defp input_path!(value, directory) do
    ensure!(is_binary(value) and value != "", "Missing artifact path")
    path = Path.expand(value, directory)
    ensure!(File.lstat!(path).type == :regular, "Artifact inputs must be regular files")
    path
  end

  defp safe_path?(path) do
    Path.type(path) == :relative and path != "" and
      not String.contains?(path, ["\\", "\0"]) and
      Enum.all?(
        String.split(String.trim_trailing(path, "/"), "/"),
        &(&1 not in ["", ".", "..", ".git", "deps", "_build", ".mix_sources.json"])
      )
  end

  defp read_json!(path), do: path |> File.read!() |> JSON.decode!()

  defp hex?(value, size),
    do: is_binary(value) and byte_size(value) == size and Regex.match?(~r/\A[0-9a-f]+\z/, value)

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  defp ensure!(true, _), do: :ok
  defp ensure!(_, reason), do: raise(reason)
end

unless System.get_env("MF_DETACHED_ARTIFACTS_TEST") == "1",
  do: MedFabric.DetachedArtifacts.main(System.argv())
