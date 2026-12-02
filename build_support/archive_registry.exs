defmodule MedEx.Build.ArchiveRegistry do
  @moduledoc false
  # Shared build-time machinery only. No published package includes this file.
  # Caller supplies an independently verified exact archive closure and genuine
  # selected locks; no family archive is fetched from the official fallback.
  @family ~w(med_ex med_ex_opus med_ex_rtc mf_exam mf_handheld mf_preview)
  @mix_paths ~w(MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE MIX_EXS MIX_TARGET)
  @hex_overrides ~w(HEX_API_KEY HEX_TOKEN HEX_API_URL HEX_MIRROR HEX_TRUSTED_MIRROR
                    HEX_MIRROR_URL HEX_TRUSTED_MIRROR_URL HEX_OFFLINE
                    HEX_UNSAFE_HTTPS HEX_UNSAFE_REGISTRY HEX_NO_VERIFY_REPO_ORIGIN
                    HEX_HTTP_PROXY HEX_HTTPS_PROXY HTTP_PROXY HTTPS_PROXY http_proxy https_proxy)

  def run!(ctx, archives, packages, action) do
    public = Path.join(ctx.stage, "registry")
    tarballs = Path.join(public, "tarballs")
    File.mkdir_p!(tarballs)

    for {name, _, _, _} = package <- packages,
        name not in @family,
        do: fetch_official_tar!(ctx, tarballs, package)

    for {_app, archive} <- archives do
      target = Path.join(tarballs, archive[:registry_name] || Path.basename(archive.archive))
      File.cp!(archive.archive, target)

      unless digest(File.read!(target)) == archive.sha256,
        do: raise("Candidate archive changed: #{archive.archive}")
    end

    key = registry_key!(ctx)

    mix!(
      ctx,
      "registry-build",
      ctx.stage,
      ["hex.registry", "build", public, "--name=hexpm", "--private-key=#{key}"],
      official_env(ctx),
      "dev"
    )

    {:ok, _} = Application.ensure_all_started(:inets)

    {:ok, server} =
      :inets.start(:httpd,
        port: 0,
        bind_address: {127, 0, 0, 1},
        server_name: ~c"localhost",
        server_root: String.to_charlist(ctx.stage),
        document_root: String.to_charlist(public)
      )

    try do
      {:httpd, ^server, info} = List.keyfind(:inets.services_info(), server, 1)
      port = Keyword.fetch!(info, :port)
      url = "http://127.0.0.1:#{port}"
      env = registry_env(ctx)

      mix!(
        ctx,
        "registry-configure",
        ctx.stage,
        [
          "hex.repo",
          "set",
          "hexpm",
          "--url",
          url,
          "--public-key",
          Path.join(public, "public_key")
        ],
        env,
        "dev"
      )

      configured =
        mix!(ctx, "registry-url", ctx.stage, ["hex.repo", "show", "hexpm", "--url"], env, "dev")

      unless String.trim(configured) == url,
        do: raise("Hex is not using the temporary loopback repo")

      action.(env, archives, url)
    after
      :inets.stop(:httpd, server)
    end
  end

  defp registry_key!(ctx) do
    retained? = ctx.optimized
    key = Path.join(if(retained?, do: ctx.evidence, else: ctx.stage), "registry-key.pem")

    case File.lstat(key) do
      {:ok, %{type: :regular, mode: mode}} when retained? and Bitwise.band(mode, 0o077) == 0 ->
        key

      {:error, :enoent} ->
        command!(ctx, "registry-key", "openssl", ["genrsa", "-out", key, "2048"], ctx.stage)
        File.chmod!(key, 0o600)
        key

      _ ->
        raise "Unsafe qualification registry key"
    end
  end

  @doc false
  def locked_registry_packages!(locks, candidates) do
    for path <- locks do
      unless File.lstat!(path).type == :regular,
        do: raise("Expected regular registry lock: #{path}")
    end

    packages =
      for path <- locks,
          {_, {:hex, package, version, _, _, _, repo, checksum}} <- read_lock(path),
          to_string(package) not in candidates,
          do: {to_string(package), version, repo, checksum}

    packages = Enum.uniq(packages)

    for {{name, version}, entries} <-
          Enum.group_by(packages, fn {name, version, _, _} ->
            {name, version}
          end),
        length(entries) != 1 do
      raise "Conflicting registry locks for #{name} #{version}"
    end

    Enum.sort(packages)
  end

  defp fetch_official_tar!(ctx, tarballs, {package, version, repo, checksum}) do
    unless repo == "hexpm" and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, package) and
             match?({:ok, _}, Version.parse(version)) and
             Regex.match?(~r/\A[0-9a-f]{64}\z/, checksum),
           do: raise("Unsupported or unchecked official dependency #{package} #{version}")

    name = "#{package}-#{version}.tar"
    target = Path.join(tarballs, name)

    unless File.exists?(target),
      do: fetch_missing_tar!(ctx, target, tarballs, name, package, version, repo, checksum)

    unless digest(File.read!(target)) == checksum, do: raise("Checksum mismatch for #{target}")
  end

  defp fetch_missing_tar!(ctx, target, tarballs, name, package, version, repo, checksum) do
    # Reuse only checksum-identical bytes. The caller's Hex configuration and
    # caches remain read-only; a different candidate at the same version is not
    # an acceptable substitute for an official archive.
    home = System.get_env("HEX_HOME") || Path.join(System.user_home!(), ".hex")

    cached =
      [ctx.hex_home, home]
      |> Enum.map(&Path.join([&1, "packages", repo, name]))
      |> Enum.find(fn path ->
        case File.lstat(path) do
          {:ok, %{type: :regular}} -> digest(File.read!(path)) == checksum
          _ -> false
        end
      end)

    if cached do
      File.cp!(cached, target)
      IO.puts("Reusing official tarball: #{package}-#{version}")
    else
      mix!(
        ctx,
        "fetch-#{package}-#{version}",
        tarballs,
        ["hex.package", "fetch", package, version, "--repo", repo],
        official_env(ctx),
        "dev"
      )
    end
  end

  def official_env(ctx) do
    preserve_proxies = ~w(HTTP_PROXY HTTPS_PROXY http_proxy https_proxy)
    [{"HEX_HOME", ctx.hex_home} | Enum.map(@hex_overrides -- preserve_proxies, &{&1, nil})]
  end

  defp registry_env(ctx) do
    [
      {"HEX_HOME", Path.join(ctx.stage, "registry-hex")},
      {"NO_PROXY", "127.0.0.1,localhost"},
      {"no_proxy", "127.0.0.1,localhost"} | Enum.map(@hex_overrides, &{&1, nil})
    ]
  end

  defp mix!(ctx, label, cwd, args, env, mix_env) do
    clean = Enum.map(@mix_paths, &{&1, nil})
    command!(ctx, label, "mix", args, cwd, [{"MIX_ENV", mix_env} | clean ++ env])
  end

  defp command!(ctx, label, program, args, cwd, env \\ []) do
    if callback = ctx[:command] do
      callback.(label, program, args, cwd, env)
    else
      {output, status} = System.cmd(program, args, cd: cwd, env: env, stderr_to_stdout: true)
      File.write!(Path.join(ctx.evidence, label <> ".log"), ["exit=#{status}\n", output])
      IO.puts("#{label} exit=#{status}")
      unless status == 0, do: raise("Registry command failed: #{label} (exit #{status})")
      output
    end
  end

  defp read_lock(path) do
    bytes = File.read!(path)
    opts = [file: path, emit_warnings: false]
    ast = Code.string_to_quoted!(bytes, opts)
    unless Macro.quoted_literal?(ast), do: raise("Expected literal Mix lock in #{path}")
    {lock, []} = Code.eval_quoted(ast, [], opts)
    unless is_map(lock), do: raise("Expected literal Mix lock in #{path}")
    lock
  end

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
