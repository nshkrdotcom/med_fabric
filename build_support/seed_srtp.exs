defmodule MedEx.Build.SRTPInput do
  @moduledoc false

  def main(["describe"]) do
    IO.puts(JSON.encode!(coordinates!()))
  end

  def main(["seed", proof_path, output]) do
    bytes = File.read!(proof_path)
    proof = JSON.decode!(bytes)
    actual = coordinates!()

    unless Enum.sort(Map.keys(proof)) == Enum.sort(~w(schema version target url archive sha256)) and
             Map.take(proof, ~w(version target url)) == actual and
             proof["schema"] == "medex.srtp_payload.v1" and
             is_binary(proof["sha256"]) and Regex.match?(~r/\A[0-9a-f]{64}\z/, proof["sha256"]),
           do: raise("Frozen SRTP payload does not match this actual Bundlex target and URL")

    archive = Path.expand(proof["archive"], Path.dirname(Path.expand(proof_path)))
    cache = apply(Bundlex.Toolchain, :bundlex_shared_path, [])
    name = apply(Zarex, :sanitize, [actual["url"]])
    destination = Path.join([cache, "precompiled", name])

    {result, 0} =
      System.cmd(
        "python3",
        [Path.join(__DIR__, "stage_srtp_payload.py"), archive, proof["sha256"], destination],
        stderr_to_stdout: true
      )

    staged = JSON.decode!(result)

    report =
      Map.merge(actual, %{
        "schema" => "medex.srtp_native_input.v1",
        "proof_sha256" => sha(bytes),
        "staged" => staged,
        "qualification_receipt" => false
      })

    File.write!(output, JSON.encode!(report), [:exclusive])
  end

  def main(["source-check", output]) do
    unless Application.get_env(:bundlex, :disable_precompiled_os_deps) == [apps: [:ex_libsrtp]],
      do: raise("Private SRTP qualification must be scoped to ex_libsrtp only")

    Code.ensure_loaded!(ExLibSRTP)
    {ExLibSRTP, reference} = apply(ExLibSRTP, :new, [])
    unless is_reference(reference), do: raise("The actual SRTP NIF did not create a context")

    paths =
      "/proc/self/maps"
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&List.last(String.split(&1)))
      |> Enum.filter(&String.starts_with?(&1, "/"))
      |> Enum.filter(&String.contains?(&1, "srtp"))
      |> Enum.uniq()
      |> Enum.sort()

    unless paths != [] and Enum.all?(paths, &(not String.contains?(&1, "/precompiled/"))),
      do: raise("Private SRTP route did not load its scoped native objects")

    files = Map.new(paths, fn path -> {path, sha(File.read!(path))} end)

    File.write!(
      output,
      JSON.encode!(%{
        route: "pkg_config",
        native_context_created: true,
        loaded_files: files,
        qualification_receipt: false
      }),
      [:exclusive]
    )
  end

  def main(_),
    do: raise("Use describe, seed INDEPENDENT_EXPECTATIONS OUTPUT or source-check OUTPUT")

  defp coordinates! do
    # These are the actual locked provider APIs, reviewed in their SHA-verified
    # Hex source. Do not infer the target URL from the host's machine name.
    for module <- [Bundlex, Bundlex.Toolchain, Membrane.PrecompiledDependencyProvider, Zarex],
        do: Code.ensure_loaded!(module)

    lock = Mix.Dep.Lock.read()

    for {app, version} <- [
          bundlex: "1.5.9",
          ex_libsrtp: "0.7.5",
          membrane_precompiled_dependency_provider: "0.2.4"
        ] do
      unless match?({:hex, ^app, ^version, _, _, _, "hexpm", _}, lock[app]),
        do: raise("Re-review changed native provider #{app} before payload qualification")
    end

    target =
      apply(Bundlex, :get_target, []) |> Map.new(fn {key, value} -> {to_string(key), value} end)

    url =
      apply(Membrane.PrecompiledDependencyProvider, :get_dependency_url, [
        :srtp,
        [version: "2.7.0"]
      ])

    %{"version" => "2.7.0", "target" => target, "url" => url}
  end

  defp sha(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end

MedEx.Build.SRTPInput.main(System.argv())
