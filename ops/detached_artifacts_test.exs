System.put_env("MF_DETACHED_ARTIFACTS_TEST", "1")
Code.require_file("detached_artifacts.exs", __DIR__)
System.delete_env("MF_DETACHED_ARTIFACTS_TEST")
ExUnit.start()

defmodule MedFabric.DetachedArtifactsTest do
  use ExUnit.Case, async: true
  alias MedFabric.DetachedArtifacts, as: Artifacts
  @moduletag :tmp_dir
  @matrix Path.expand("../build_support/release_matrix.json", __DIR__)

  setup %{tmp_dir: root} do
    matrix = @matrix |> File.read!() |> JSON.decode!()

    packages =
      Map.new(matrix["packages"], fn declaration ->
        name = declaration["name"]
        package = Path.join(root, name)
        File.mkdir!(package)
        File.write!(Path.join(package, "mix.exs"), "# Exact archived source for #{name}\n")
        File.chmod!(Path.join(package, "mix.exs"), 0o644)

        {files, directories} = source_files(name, package)

        requirements =
          case name do
            "mf_preview" -> ~w(med_ex med_ex_opus med_ex_rtc)
            name when name in ~w(mf_exam mf_handheld) -> ["med_ex"]
            _ -> []
          end

        requirements =
          for dependency <- requirements do
            version = Enum.find(matrix["packages"], &(&1["name"] == dependency))["requirement"]

            {dependency,
             [
               {"requirement", version},
               {"optional", false},
               {"app", dependency},
               {"repository", "hexpm"}
             ]}
          end

        metadata = [
          {"name", name},
          {"app", name},
          {"version", declaration["version"]},
          {"requirements", requirements},
          {"files", files ++ directories}
        ]

        File.write!(
          Path.join(package, "metadata.config"),
          Enum.map(metadata, &:io_lib.format(~c"~tp.~n", [&1]))
        )

        {_, 0} =
          System.cmd("tar", [
            "-czf",
            Path.join(package, "contents.tar.gz"),
            "-C",
            package | files
          ])

        archive = Path.join(root, "#{name}.tar")

        {_, 0} =
          System.cmd("tar", ["-cf", archive, "-C", package, "metadata.config", "contents.tar.gz"])

        entry = %{
          "archive" => Path.basename(archive),
          "sha256" => sha(File.read!(archive)),
          "source_revision" => String.duplicate("a", 40),
          "origin" => "candidate",
          "version" => declaration["version"],
          "requirement" => declaration["requirement"],
          "build" => declaration["build"]
        }

        entry =
          if declaration["build"] == "weld" do
            release = "#{name}-release.json"

            File.write!(
              Path.join(root, release),
              JSON.encode!(%{
                "schema" => "weld.bundle/2",
                "artifact" => name,
                "package" => name,
                "version" => declaration["version"],
                "layout" => if(name == "med_ex", do: "components", else: "flat"),
                "bundle_id" => String.duplicate("b", 64),
                "source" => %{"commit" => entry["source_revision"]},
                "archive_sha256" => entry["sha256"],
                "files" => %{
                  "package" => %{
                    "path" => "package.tar",
                    "sha256" => entry["sha256"],
                    "size" => File.stat!(archive).size
                  }
                }
              })
            )

            Map.put(entry, "prepared_release", release)
          else
            entry
          end

        {name, entry}
      end)

    manifest = Path.join(root, "manifest.json")

    File.write!(
      manifest,
      JSON.encode!(%{
        "schema" => "medfabric.detached_inputs.v3",
        "registry" => "candidate",
        "selection" => %{"repository" => "med_fabric", "all" => true, "package" => nil},
        "expected_keys" => Enum.sort(Map.keys(packages)),
        "packages" => packages
      })
    )

    work = Path.join(root, "verification")
    File.mkdir!(work)

    expected = %{
      "schema" => "medfabric.release_expectations.v1",
      "selection" => %{"repository" => "med_fabric", "all" => true, "package" => nil},
      "expected_keys" => Enum.sort(Map.keys(packages)),
      "packages" =>
        Map.new(packages, fn {name, entry} ->
          {name, Map.take(entry, ~w(origin source_revision))}
        end)
    }

    %{root: root, manifest: manifest, work: work, expected: expected}
  end

  defp source_files("med_ex_opus", package) do
    relative = "lib/med_ex/opus/provider.ex"
    path = Path.join(package, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "# Packed without explicit directory entries\n")
    {["mix.exs", relative], ~w(lib lib/med_ex lib/med_ex/opus)}
  end

  defp source_files(_, _), do: {["mix.exs"], []}

  test "the six actual archive inventories and prepared identities are recorded", c do
    inputs = Artifacts.inputs!(@matrix, c.manifest, c.work, c.expected)
    assert map_size(inputs["packages"]) == 6
    assert inputs["packages"]["mf_exam"]["prepared"]["identity"] == String.duplicate("b", 64)
    assert inputs["packages"]["mf_preview"]["files"]["mix.exs"]["bytes"] > 0
    assert inputs["packages"]["med_ex_opus"]["prepared"] == nil

    assert Map.keys(inputs["packages"]["med_ex_opus"]["files"]) |> Enum.sort() ==
             ~w(lib/med_ex/opus/provider.ex mix.exs)
  end

  test "a declared directory needs an archive entry or an archived descendant", c do
    package = Path.join(c.root, "med_ex_opus")
    metadata = Path.join(package, "metadata.config")
    {:ok, entries} = :file.consult(String.to_charlist(metadata))
    {"files", files} = List.keyfind(entries, "files", 0)
    entries = List.keyreplace(entries, "files", 0, {"files", ["not-present" | files]})

    File.write!(metadata, Enum.map(entries, &:io_lib.format(~c"~tp.~n", [&1])))
    archive = Path.join(c.root, "med_ex_opus.tar")

    {_, 0} =
      System.cmd("tar", ["-cf", archive, "-C", package, "metadata.config", "contents.tar.gz"])

    manifest =
      c.manifest
      |> File.read!()
      |> JSON.decode!()
      |> put_in(["packages", "med_ex_opus", "sha256"], sha(File.read!(archive)))

    File.write!(c.manifest, JSON.encode!(manifest))

    assert_raise RuntimeError, ~r/Hex package inventory differs for med_ex_opus/, fn ->
      Artifacts.inputs!(@matrix, c.manifest, c.work, c.expected)
    end
  end

  test "a matching version cannot substitute different tar bytes", c do
    File.write!(Path.join(c.root, "med_ex.tar"), "changed", [:append])

    assert_raise RuntimeError, ~r/Archive checksum differs/, fn ->
      Artifacts.inputs!(@matrix, c.manifest, c.work, c.expected)
    end
  end

  test "a Weld release identity must bind the supplied archive and source revision", c do
    release = Path.join(c.root, "med_ex-release.json")

    changed =
      release
      |> File.read!()
      |> JSON.decode!()
      |> put_in(["source", "commit"], String.duplicate("c", 40))

    File.write!(release, JSON.encode!(changed))

    assert_raise RuntimeError, ~r/Prepared Weld identity/, fn ->
      Artifacts.inputs!(@matrix, c.manifest, c.work, c.expected)
    end
  end

  test "installed lock checksums and individual source files must match", c do
    inputs = Artifacts.inputs!(@matrix, c.manifest, c.work, c.expected)
    consumer = Path.join(c.root, "consumer")
    File.mkdir!(consumer)

    lock =
      for name <- ~w(med_ex mf_exam), into: %{} do
        destination = Path.join([consumer, "deps", name])
        File.mkdir_p!(destination)
        File.cp!(Path.join([c.root, name, "mix.exs"]), Path.join(destination, "mix.exs"))
        File.chmod!(Path.join(destination, "mix.exs"), 0o644)
        app = String.to_atom(name)
        package = inputs["packages"][name]

        {app,
         {:hex, app, package["version"], String.duplicate("d", 64), [:mix], [], "hexpm",
          package["sha256"]}}
      end

    File.write!(Path.join(consumer, "mix.lock"), inspect(lock, limit: :infinity))
    assert %{"role" => "exam"} = Artifacts.installed!(inputs, consumer, "exam")
    File.write!(Path.join([consumer, "deps", "mf_exam", "mix.exs"]), "altered")

    assert_raise RuntimeError, ~r/Installed file differs/, fn ->
      Artifacts.installed!(inputs, consumer, "exam")
    end

    File.cp!(
      Path.join([c.root, "mf_exam", "mix.exs"]),
      Path.join([consumer, "deps", "mf_exam", "mix.exs"])
    )

    wrong = Map.update!(lock, :mf_exam, &put_elem(&1, 7, String.duplicate("e", 64)))
    File.write!(Path.join(consumer, "mix.lock"), inspect(wrong, limit: :infinity))

    assert_raise RuntimeError, ~r/Installed Hex checksum differs/, fn ->
      Artifacts.installed!(inputs, consumer, "exam")
    end

    File.write!(Path.join(consumer, "mix.lock"), ~S|%{mf_exam: raise("must not execute")}|)

    assert_raise RuntimeError, ~r/Expected literal installed lock/, fn ->
      Artifacts.installed!(inputs, consumer, "exam")
    end
  end

  test "candidate repository bytes cannot be labelled official registry proof" do
    assert %{"kind" => "official"} =
             Artifacts.registry!(%{"registry" => "official"}, "https://repo.hex.pm")

    assert %{"kind" => "candidate"} =
             Artifacts.registry!(%{"registry" => "candidate"}, "http://127.0.0.1:4567")

    assert_raise RuntimeError, ~r/official Hex registry origin/, fn ->
      Artifacts.registry!(%{"registry" => "official"}, "http://127.0.0.1:4567")
    end

    assert_raise RuntimeError, ~r/embedded credentials/, fn ->
      Artifacts.registry!(%{"registry" => "candidate"}, "https://secret@example.test")
    end

    for origin <- [
          "https://repo.hex.pm/",
          "https://REPO.HEX.PM./registry",
          "https://repo.hex.pm:443"
        ] do
      assert_raise RuntimeError, ~r/explicitly configured signed registry/, fn ->
        Artifacts.registry!(%{"registry" => "candidate"}, origin)
      end
    end

    assert_raise RuntimeError, ~r/Invalid registry URL/, fn ->
      Artifacts.registry!(%{"registry" => "candidate"}, "https://example.test /registry")
    end
  end

  test "direct packages shipping a mix.lock fail archive policy even when listed in metadata",
       c do
    matrix = @matrix |> File.read!() |> JSON.decode!()

    for target <- ~w(mf_handheld mf_preview) do
      work = Path.join(c.root, "lock-policy-" <> target)
      File.mkdir_p!(work)
      archive = Path.join(work, target <> ".tar")

      reqs =
        case target do
          "mf_preview" -> ~w(med_ex med_ex_opus med_ex_rtc)
          "mf_handheld" -> ["med_ex"]
        end

      requirements =
        for dependency <- reqs do
          version = Enum.find(matrix["packages"], &(&1["name"] == dependency))["requirement"]

          {dependency,
           [
             {"requirement", version},
             {"optional", false},
             {"app", dependency},
             {"repository", "hexpm"}
           ]}
        end

      metadata =
        [
          {"name", target},
          {"app", target},
          {"version", Enum.find(matrix["packages"], &(&1["name"] == target))["version"]},
          {"requirements", requirements},
          {"files", ["mix.exs", "mix.lock"]}
        ]
        |> Enum.map(&:io_lib.format(~c"~tp.~n", [&1]))
        |> IO.iodata_to_binary()

      contents_path = Path.join(work, "contents.tar.gz")

      :ok =
        :erl_tar.create(
          String.to_charlist(contents_path),
          [{~c"mix.exs", "defmodule X, do: :ok\n"}, {~c"mix.lock", "%{}\n"}],
          [:compressed]
        )

      contents = File.read!(contents_path)

      :ok =
        :erl_tar.create(String.to_charlist(archive), [
          {~c"metadata.config", metadata},
          {~c"contents.tar.gz", contents}
        ])

      manifest =
        c.manifest
        |> File.read!()
        |> JSON.decode!()
        |> put_in(["packages", target, "archive"], archive)
        |> put_in(["packages", target, "sha256"], sha(File.read!(archive)))

      manifest_path = Path.join(c.root, "lock-policy-" <> target <> ".json")
      File.write!(manifest_path, JSON.encode!(manifest))

      assert_raise RuntimeError, ~r/Packaged source lock in #{target}/, fn ->
        Artifacts.inputs!(@matrix, manifest_path, work, c.expected)
      end
    end
  end

  test "each owning package verifies only its exact declared closure without siblings", c do
    cases = [
      {"med_ex", ["med_ex"]},
      {"med_ex_opus", ["med_ex_opus"]},
      {"med_ex_rtc", ["med_ex_rtc"]},
      {"mf_exam", ~w(med_ex mf_exam)},
      {"mf_handheld", ~w(med_ex mf_handheld)},
      {"mf_preview", ~w(med_ex med_ex_opus med_ex_rtc mf_preview)}
    ]

    for {name, keys} <- cases do
      {path, expected} = selected(c, name, keys)
      result = verify(c, path, expected)
      assert result["expected_keys"] == Enum.sort(keys)
      assert Enum.sort(Map.keys(result["packages"])) == Enum.sort(keys)
      assert result["selection"] == expected["selection"]
    end
  end

  test "extra, missing and self-approved subsets cannot change the independent closure", c do
    {path, expected} = selected(c, "mf_preview", ~w(med_ex med_ex_opus med_ex_rtc mf_preview))
    original = read(path)
    all = read(c.manifest)["packages"]

    for packages <- [
          Map.delete(original["packages"], "med_ex_opus"),
          Map.put(original["packages"], "mf_exam", all["mf_exam"])
        ] do
      File.write!(path, JSON.encode!(%{original | "packages" => packages}))

      assert_raise RuntimeError, ~r/independently resolved closure/, fn ->
        verify(c, path, expected)
      end
    end

    File.write!(path, JSON.encode!(original))

    for keys <- [~w(med_ex mf_preview), ~w(med_ex med_ex_opus med_ex_rtc mf_exam mf_preview)] do
      changed = %{
        expected
        | "expected_keys" => keys,
          "packages" => Map.take(c.expected["packages"], keys)
      }

      manifest = %{original | "expected_keys" => keys, "packages" => Map.take(all, keys)}
      File.write!(path, JSON.encode!(manifest))
      assert_raise RuntimeError, ~r/wrong package closure/, fn -> verify(c, path, changed) end
    end
  end

  test "owning repository, mutually exclusive selector and frozen source are mandatory", c do
    {path, expected} = selected(c, "med_ex_rtc", ["med_ex_rtc"])
    original = read(path)

    for selection <- [
          %{"repository" => "unknown", "all" => false, "package" => "med_ex_rtc"},
          %{"repository" => "med_ex", "all" => true, "package" => "med_ex_rtc"},
          %{"repository" => "med_ex", "all" => false, "package" => nil},
          %{"repository" => "med_fabric", "all" => false, "package" => "med_ex_rtc"}
        ] do
      File.write!(path, JSON.encode!(%{original | "selection" => selection}))

      assert_raise RuntimeError, ~r/owning selection/, fn ->
        verify(c, path, %{expected | "selection" => selection})
      end
    end

    changed =
      put_in(original, ["packages", "med_ex_rtc", "source_revision"], String.duplicate("f", 40))

    File.write!(path, JSON.encode!(changed))
    assert_raise RuntimeError, ~r/frozen source differs/, fn -> verify(c, path, expected) end
    File.write!(path, JSON.encode!(original))
    other = put_in(expected, ["selection", "package"], "med_ex_opus")

    assert_raise RuntimeError, ~r/independently resolved closure/, fn ->
      verify(c, path, other)
    end
  end

  test "released Opus retains its authenticated original archive beside newer candidates", c do
    {path, expected} = selected(c, "mf_preview", ~w(med_ex med_ex_opus med_ex_rtc mf_preview))
    expected = released_opus(c, path, expected)
    result = verify(c, path, expected)
    assert result["packages"]["med_ex_opus"]["origin"] == "released"
    assert result["packages"]["med_ex_opus"]["source_revision"] == String.duplicate("c", 40)
    assert result["packages"]["med_ex"]["source_revision"] == String.duplicate("a", 40)
    original = read(path)

    substitute =
      put_in(original, ["packages", "med_ex_opus", "sha256"], String.duplicate("f", 64))

    File.write!(path, JSON.encode!(substitute))

    assert_raise RuntimeError, ~r/Released archive substitution/, fn ->
      verify(c, path, expected)
    end

    File.write!(path, JSON.encode!(original))

    for {field, reason} <- [
          {"lock_sha256", ~r/Released lock differs/},
          {"release_evidence_sha256", ~r/Released source evidence differs/},
          {"trusted_key_sha256", ~r/trust root differs/}
        ] do
      wrong = put_in(expected, ["packages", "med_ex_opus", field], String.duplicate("f", 64))
      assert_raise RuntimeError, reason, fn -> verify(c, path, wrong) end
    end

    File.write!(expected["packages"]["med_ex_opus"]["signature"], "not a signature")

    assert_raise RuntimeError, ~r/Unauthenticated released source evidence/, fn ->
      verify(c, path, expected)
    end
  end

  test "released expectation CLI makes trust paths independent of output location", c do
    {path, expected} = selected(c, "med_ex_opus", ["med_ex_opus"])
    expected = released_opus(c, path, expected)
    approved = expected["packages"]["med_ex_opus"]

    approved =
      Enum.reduce(~w(public_key signature), approved, fn key, acc ->
        Map.update!(acc, key, &Path.relative_to(&1, c.root))
      end)

    bundle = Path.join(c.root, "released-inputs.json")
    File.write!(bundle, JSON.encode!(%{"expectations" => %{"med_ex_opus" => approved}}))
    plan = Path.join(c.root, "plan.json")

    File.write!(
      plan,
      JSON.encode!(%{
        "repository" => "med_ex",
        "selection" => %{"all" => false, "package" => "med_ex_opus"},
        "expected_keys" => ["med_ex_opus"]
      })
    )

    repos = Path.join(c.root, "repos.json")
    File.write!(repos, "{}")
    destination = Path.join(c.root, "separate-evidence")
    File.mkdir!(destination)
    output = Path.join(destination, "expectations.json")
    assert :ok = Artifacts.main(["expectations", @matrix, plan, repos, bundle, output])
    assert read(output)["packages"]["med_ex_opus"] == expected["packages"]["med_ex_opus"]
  end

  test "source selector files cannot enter an otherwise valid selected archive", c do
    {path, expected} = selected(c, "med_ex_opus", ["med_ex_opus"])
    package = Path.join(c.root, "med_ex_opus")
    File.write!(Path.join(package, ".mix_sources.json"), "{}")
    metadata = Path.join(package, "metadata.config")
    {:ok, entries} = :file.consult(String.to_charlist(metadata))
    {"files", files} = List.keyfind(entries, "files", 0)
    entries = List.keyreplace(entries, "files", 0, {"files", [".mix_sources.json" | files]})
    File.write!(metadata, Enum.map(entries, &:io_lib.format(~c"~tp.~n", [&1])))

    {_, 0} =
      System.cmd("tar", [
        "-czf",
        Path.join(package, "contents.tar.gz"),
        "-C",
        package,
        "mix.exs",
        "lib/med_ex/opus/provider.ex",
        ".mix_sources.json"
      ])

    archive = Path.join(c.root, "med_ex_opus.tar")

    {_, 0} =
      System.cmd("tar", ["-cf", archive, "-C", package, "metadata.config", "contents.tar.gz"])

    document = put_in(read(path), ["packages", "med_ex_opus", "sha256"], sha(File.read!(archive)))
    File.write!(path, JSON.encode!(document))
    assert_raise RuntimeError, ~r/Unsafe archived path/, fn -> verify(c, path, expected) end
  end

  defp selected(c, name, keys) do
    keys = Enum.sort(keys)
    repository = if String.starts_with?(name, "med_ex"), do: "med_ex", else: "med_fabric"
    selection = %{"repository" => repository, "all" => false, "package" => name}
    original = read(c.manifest)

    document = %{
      original
      | "selection" => selection,
        "expected_keys" => keys,
        "packages" => Map.take(original["packages"], keys)
    }

    path = Path.join(c.root, "selected-#{name}.json")
    File.write!(path, JSON.encode!(document))

    expected = %{
      c.expected
      | "selection" => selection,
        "expected_keys" => keys,
        "packages" => Map.take(c.expected["packages"], keys)
    }

    {path, expected}
  end

  defp verify(c, path, expected) do
    work = Path.join(c.root, "verify-#{System.unique_integer([:positive])}")
    File.mkdir!(work)
    Artifacts.inputs!(@matrix, path, work, expected)
  end

  # This is signed test provenance for generated fixture archives, never a
  # release receipt or a substitute for an actual published Hex lock.
  defp released_opus(c, path, expected) do
    document = read(path)
    entry = document["packages"]["med_ex_opus"]
    revision = String.duplicate("c", 40)
    lock = Path.join(c.root, "released-opus.lock")

    File.write!(
      lock,
      inspect(%{
        med_ex_opus:
          {:hex, :med_ex_opus, entry["version"], String.duplicate("d", 64), [:mix], [], "hexpm",
           entry["sha256"]}
      })
    )

    receipt = Path.join(c.root, "released-opus.json")

    File.write!(
      receipt,
      JSON.encode!(%{
        "package" => "med_ex_opus",
        "version" => entry["version"],
        "archive_sha256" => entry["sha256"],
        "source_revision" => revision
      })
    )

    private_key = Path.join(c.root, "test-private.pem")
    public_key = Path.join(c.root, "test-public.pem")
    signature = Path.join(c.root, "test-signature")

    {_, 0} =
      System.cmd(
        "openssl",
        ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", private_key],
        stderr_to_stdout: true
      )

    {_, 0} = System.cmd("openssl", ["pkey", "-in", private_key, "-pubout", "-out", public_key])

    {_, 0} =
      System.cmd("openssl", ["dgst", "-sha256", "-sign", private_key, "-out", signature, receipt])

    entry =
      Map.merge(entry, %{
        "origin" => "released",
        "source_revision" => revision,
        "released_lock" => lock,
        "release_evidence" => receipt
      })

    File.write!(path, JSON.encode!(put_in(document, ["packages", "med_ex_opus"], entry)))

    approved =
      Map.take(entry, ~w(origin source_revision sha256))
      |> Map.merge(%{
        "lock_sha256" => sha(File.read!(lock)),
        "release_evidence_sha256" => sha(File.read!(receipt)),
        "public_key" => public_key,
        "signature" => signature,
        "trusted_key_sha256" => sha(File.read!(public_key))
      })

    put_in(expected, ["packages", "med_ex_opus"], approved)
  end

  defp read(path), do: path |> File.read!() |> JSON.decode!()

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
