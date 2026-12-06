Code.require_file("handheld/lab.exs", __DIR__)
Code.require_file("handheld/process_lab.exs", __DIR__)
Code.require_file("handheld/oracle.exs", __DIR__)
Code.require_file("handheld/soak.exs", __DIR__)

defmodule MedFabric.HandheldAcceptance do
  @moduledoc false
  alias MedFabric.Acceptance.{Oracle, ProcessLab, Soak}
  alias MedFabric.HandheldDemo, as: Demo
  import Oracle, only: [check!: 2, read: 1, sha: 1, integer: 1]

  @root Path.expand("..", __DIR__)
  @suites ~w(paired spot-check browser-microphone)
  @checkpoint_suite "checkpoint-recovery"
  @command_suite "command-recovery"
  @restart_suite "paired-restart"
  @cold_suite "cold-reconnect"
  @reconnect_budget_ms 20_000
  @limits %{
    pending_frames: 16,
    pending_bytes: 262_144,
    spool_bytes: 67_108_864,
    # Preserve the payload baseline; account for MEX1's 48-byte envelope apart.
    frame_bytes: 65_536,
    wire_frame_bytes: 65_584,
    metadata_records: 100_000
  }
  @faults ~w(staged_before_checkpoint.audio durable_before_projection.audio
             journal_sync.audio chunk_append.audio chunk_preamble_sync.audio
             chunk_directory_sync.audio manifest_install.all db_completion.all)

  def main(args) do
    {opts, suite, preview, seconds, required} = options!(args)
    Process.put(:mf_reconnect_at, opts[:reconnect_at])
    Process.put(:mf_selected_fault, opts[:fault])
    {directory, report_path, temporary?} = run_paths!(opts)
    started = System.monotonic_time(:millisecond)
    Process.flag(:trap_exit, true)
    initialize_report!(directory, suite, seconds, required)

    run_suites!(
      directory,
      required,
      preview,
      opts[:installed_consumers],
      seconds,
      report_path,
      temporary?,
      started
    )

    if report().passed, do: IO.puts("Passed: #{Enum.join(required, ", ")}"), else: System.halt(1)
  end

  defp options!(args) do
    {opts, rest, errors} =
      OptionParser.parse(args,
        strict: [
          run_dir: :string,
          suite: :string,
          preview: :string,
          fhir: :string,
          report: :string,
          seconds: :integer,
          reconnect_at: :integer,
          fault: :string,
          installed_consumers: :string
        ]
      )

    suite = opts[:suite] || "paired"
    preview = opts[:preview] || "off"
    seconds = opts[:seconds] || 1740

    validate_suite!(suite, preview, rest, errors)
    validate_duration!(suite, seconds, opts)

    validate_reconnect_and_fault!(suite, seconds, opts)
    required = if suite == "all", do: @suites, else: [suite]

    check!(
      "spot-check" not in required or opts[:fhir] == "hapi",
      "Spot-check requires --fhir hapi"
    )

    {opts, suite, preview, seconds, required}
  end

  defp validate_reconnect_and_fault!(suite, seconds, opts) do
    check!(
      is_nil(opts[:reconnect_at]) or
        (suite == "soak" and opts[:reconnect_at] in [400, 1700] and seconds == 1740),
      "Controlled reconnect requires --suite soak --seconds 1740 --reconnect-at 400|1700"
    )

    check!(
      (suite == "fault" and opts[:fault] in @faults) or
        (suite != "fault" and is_nil(opts[:fault])),
      "Fault suite requires one declared --fault seam"
    )
  end

  defp validate_suite!(suite, preview, rest, errors) do
    check!(
      rest in [[], ["acceptance"]] and errors == [] and
        suite in (@suites ++
                    [
                      "all",
                      "soak",
                      "fault",
                      "paired-faults",
                      "paired-baseline",
                      @checkpoint_suite,
                      @command_suite,
                      @restart_suite,
                      @cold_suite
                    ]) and
        preview in ["off", "isolated"],
      """
      Usage: elixir ops/handheld_acceptance.exs
        --suite paired|spot-check|browser-microphone|paired-faults|paired-baseline|
                checkpoint-recovery|command-recovery|paired-restart|cold-reconnect|all|soak|fault
        --preview off|isolated [--fhir hapi] [--run-dir DIR] [--report FILE]
        [--seconds 3..1740] [--reconnect-at 400|1700] [--fault SEAM]
        [--installed-consumers DIR]
      """
    )

    check!(
      suite != "paired-baseline" or preview == "isolated",
      "Baseline diagnosis requires isolated Preview"
    )
  end

  defp validate_duration!(suite, seconds, opts) do
    check!(
      if(suite == "soak",
        do: seconds in 3..1740,
        else: is_nil(opts[:seconds])
      ),
      "Soak requires a duration from 3 to 1740 seconds"
    )

    check!(
      not (suite == "all" or (suite == "soak" and seconds == 1740)) or
        is_binary(opts[:installed_consumers]),
      "Release native and full soak gates require verified installed archive consumers"
    )
  end

  defp run_paths!(opts) do
    temporary? = is_nil(opts[:run_dir])

    directory =
      Path.expand(opts[:run_dir] || Path.join(System.tmp_dir!(), "mf-native-#{Demo.token(12)}"))

    report_path =
      if opts[:report],
        do: Path.expand(opts[:report]),
        else: if(temporary?, do: nil, else: Path.join(directory, "report.json"))

    case File.lstat(directory) do
      {:ok, %{type: :directory}} ->
        check!(File.ls!(directory) == [], "Choose a new empty run directory")

      {:error, :enoent} ->
        :ok

      _ ->
        raise "Unsafe lab directory"
    end

    {directory, report_path, temporary?}
  end

  defp initialize_report!(directory, suite, seconds, required) do
    ProcessLab.init(
      directory,
      %{
        "paired" => 900_000,
        "paired-faults" => 180_000,
        "fault" => 180_000,
        "paired-baseline" => 240_000,
        @checkpoint_suite => 120_000,
        @command_suite => 120_000,
        @restart_suite => 240_000,
        @cold_suite => 240_000,
        "spot-check" => 300_000,
        "browser-microphone" => 300_000,
        "all" => 1_500_000,
        "soak" => (seconds + 180) * 1000
      }[suite]
    )

    Process.put(:mf_report, %{
      schema: "medfabric.acceptance.v2",
      storage_revision: 4,
      runner: "elixir-native",
      passed: false,
      required_suites: required,
      skipped_required: required,
      configured_limits: @limits,
      scenarios: %{},
      service_versions: %{},
      source_identities: %{},
      review_revisions: [],
      fhir_external_ids: [],
      raw_payload_digests: %{},
      oracle_payload_digests: %{},
      clock_holdout_violations: nil,
      unknown_command_outcome_exercised: false,
      preview_os_process_killed: false,
      bounds_respected: false
    })
  end

  defp run_suites!(
         directory,
         required,
         preview,
         installed_consumers,
         seconds,
         report_path,
         temporary?,
         started
       ) do
    prerequisites!()
    Demo.prepare!(directory)
    lab = initialize!(directory, required, preview, installed_consumers)

    evidence = Path.dirname(report_path || Path.join(directory, "report.json"))

    _ =
      Enum.reduce(required, lab, fn name, lab ->
        start = System.monotonic_time(:millisecond)
        lab = run_suite!(name, lab, seconds, evidence)

        scenario(
          name <> "-elapsed-seconds",
          (System.monotonic_time(:millisecond) - start) / 1000
        )

        update(:skipped_required, &List.delete(&1, name))
        lab
      end)

    builds =
      Path.wildcard(Path.join(directory, "qualification/build-*.json"))
      |> Enum.map(&(File.read!(&1) |> JSON.decode!()))

    record(%{passed: true, fault_builds: builds})
  rescue
    error -> report_failure(directory, error, __STACKTRACE__)
  after
    cleanup_processes!()

    record(%{
      elapsed_seconds: (System.monotonic_time(:millisecond) - started) / 1000,
      processes: ProcessLab.evidence()
    })

    if report_path, do: write_report!(report_path, report())
    # Preserve a failed run for diagnosis, but never silently retain a success
    # full of synthetic credentials. Explicit --run-dir is always retained.
    if temporary? and report().passed, do: File.rm_rf!(directory)
    unless report().passed, do: IO.puts(:stderr, "Private lab: #{directory}")
  end

  defp run_suite!("paired", lab, _, _), do: paired!(lab)
  defp run_suite!("paired-baseline", lab, _, _), do: baseline!(lab)

  defp run_suite!("paired-faults", lab, _, _) do
    lab = monitor_faults!(lab)
    network_denials!(lab)
    lab
  end

  defp run_suite!(@checkpoint_suite, lab, _, _) do
    {lab, _} =
      paired_case!(
        lab,
        "durable_before_projection",
        %{"seconds" => 4},
        "durable_before_projection.audio"
      )

    {lab, _} = paired_case!(lab, "journal_sync", %{"seconds" => 4}, "journal_sync.audio")
    lab
  end

  defp run_suite!(@command_suite, lab, _, _), do: command_recovery!(lab)
  defp run_suite!(@restart_suite, lab, _, _), do: source_reset_and_restart!(lab)
  defp run_suite!(@cold_suite, lab, _, _), do: cold_reconnect!(lab)

  defp run_suite!("fault", lab, _, _) do
    fault = Process.get(:mf_selected_fault)
    name = fault |> String.split(".") |> hd()
    {lab, _} = paired_case!(lab, name, %{"seconds" => 4}, fault)
    lab
  end

  defp run_suite!("soak", lab, seconds, evidence), do: soak!(lab, seconds, evidence)
  defp run_suite!("spot-check", lab, _, _), do: spot!(lab)
  defp run_suite!("browser-microphone", lab, _, _), do: browser!(lab)

  defp report_failure(directory, error, stacktrace) do
    # Keep reports non-secret; the stack location identifies the failing gate.
    location =
      Enum.find(stacktrace, fn {module, _, _, _} ->
        module in [__MODULE__, Oracle, ProcessLab]
      end)

    record(%{
      passed: false,
      error: inspect(error.__struct__),
      failure_location: format_location(location)
    })

    # A prerequisite may fail before Demo.prepare!/1 creates the private lab.
    logs = Path.join(directory, "logs")
    failure = Path.join(logs, "native-failure.log")

    with :ok <- File.mkdir_p(directory),
         :ok <- File.chmod(directory, 0o700),
         :ok <- File.mkdir_p(logs),
         :ok <- File.write(failure, Exception.format(:error, error, stacktrace), [:exclusive]),
         :ok <- File.chmod(failure, 0o600) do
      :ok
    else
      {:error, reason} -> IO.puts(:stderr, "Could not save private failure log: #{reason}")
    end

    IO.puts(
      :stderr,
      "Native acceptance failed at #{inspect(format_location(location))}; inspect the private lab logs"
    )
  end

  defp cleanup_processes! do
    try do
      ProcessLab.close!()
    rescue
      _ -> record(%{passed: false, cleanup_error: "Owned process cleanup failed"})
    end

    if name = Process.get(:mf_hapi_container) do
      try do
        System.cmd("timeout", ["15", "docker", "rm", "-f", name], stderr_to_stdout: true)

        case System.cmd("timeout", ["5", "docker", "inspect", name], stderr_to_stdout: true) do
          {_, 0} -> record(%{passed: false, cleanup_error: "Owned HAPI container still exists"})
          _ -> :ok
        end
      rescue
        _ -> record(%{passed: false, cleanup_error: "Owned HAPI cleanup failed"})
      end
    end
  end

  defp format_location({module, function, _, meta}),
    do: %{module: inspect(module), function: to_string(function), line: meta[:line]}

  defp format_location(_), do: nil
  defp report, do: Process.get(:mf_report)
  defp record(values), do: Process.put(:mf_report, Map.merge(report(), values))
  defp update(key, fun), do: record(%{key => fun.(Map.fetch!(report(), key))})
  defp scenario(name, values), do: update(:scenarios, &Map.put(&1, name, values))
  defp append(key, value), do: update(key, &(&1 ++ [value]))

  defp prerequisites! do
    for binary <- ~w(mix elixir initdb postgres psql openssl flock bwrap setsid timeout kill) do
      check!(System.find_executable(binary) != nil, "Missing prerequisite #{binary}")
    end

    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)
    :ok = :httpc.set_options(cookies: :enabled)
  end

  defp initialize!(directory, required, preview, installed_consumers) do
    cfg = read(Path.join(directory, "server.json"))
    client = read(Path.join(directory, "handheld-a.json"))

    env =
      System.get_env()
      |> Enum.reject(fn {key, _} ->
        String.starts_with?(key, "PG") or
          key in ~w(SSLKEYLOGFILE MIX_ENV MIX_EXS MIX_TARGET MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE DATABASE_URL MF_EXAM_CONFIG MF_PREVIEW_CONFIG)
      end)
      |> Map.new()
      |> Map.merge(%{
        "PGHOST" => "127.0.0.1",
        "PGPORT" => to_string(cfg["postgres_port"]),
        "PGUSER" => "lab",
        "PGDATABASE" => "postgres",
        "PGPASSWORD" => File.read!(Path.join(directory, "postgres.credential"))
      })

    lab = %{
      dir: directory,
      cfg: cfg,
      client: client,
      env: env,
      server: nil,
      fault_build?: false,
      preview: nil,
      preview?: preview == "isolated",
      installed_consumers: if(installed_consumers, do: Path.expand(installed_consumers))
    }

    if lab.installed_consumers, do: verify_installed!(lab)
    record_source_identity!(lab)

    run!(lab, "initdb", "initdb", [
      "-D",
      at(lab, "pgdata"),
      "-U",
      "lab",
      "--auth-local=trust",
      "--auth-host=scram-sha-256",
      "--pwfile",
      at(lab, "postgres.credential"),
      "--no-locale"
    ])

    postgres =
      launch!(lab, "postgres", "postgres", [
        "-D",
        at(lab, "pgdata"),
        "-c",
        "unix_socket_directories=",
        "-h",
        "127.0.0.1",
        "-p",
        to_string(cfg["postgres_port"]),
        "-c",
        "log_lock_waits=on",
        "-c",
        "deadlock_timeout=150ms",
        "-c",
        "log_line_prefix=%m [%p] xid=%x ",
        "-c",
        "log_statement=none"
      ])

    ProcessLab.wait!(fn -> sql_ready?(lab) end, 30_000, postgres, "PostgreSQL")

    observer =
      launch!(lab, "pg-lock-observer", "python3", [
        Path.join(@root, "ops/pg_lock_observer.py"),
        "--output",
        at(lab, "qualification/pg-waits.jsonl"),
        "--stop",
        at(lab, "qualification/pg-waits.stop")
      ])

    ProcessLab.wait!(
      fn -> log_contains?(observer, "PG18 lock observer ready") end,
      5_000,
      observer,
      "persistent lock observer"
    )

    lab = if "spot-check" in required, do: hapi!(lab), else: lab
    lab = if lab.preview?, do: start_preview!(lab), else: lab

    lab = put_in(lab.cfg["checkpoint_timings"], at(lab, "qualification/checkpoint-timings.jsonl"))

    save(at(lab, "server.json"), lab.cfg)
    lab = start_server!(lab)

    relay =
      launch!(lab, "tls-relay", "elixir", [
        Path.join(@root, "ops/handheld_demo.exs"),
        "relay",
        "--run-dir",
        directory
      ])

    ProcessLab.wait!(
      fn -> log_contains?(relay, "TLS relay ready") end,
      20_000,
      relay,
      "TLS relay"
    )

    login!(lab)
  end

  defp verify_installed!(lab) do
    inputs = Path.join(lab.installed_consumers, "artifacts.json")
    verified = read(inputs)
    registry = read(Path.join(lab.installed_consumers, "registry.json"))

    check!(
      verified["schema"] == "medfabric.detached_verified.v3",
      "Missing verified archive inputs"
    )

    check!(registry["kind"] == verified["registry"], "Installed registry identity differs")

    installed =
      for role <- ~w(exam handheld preview) do
        output = at(lab, "#{role}-installed.json")

        run!(lab, "verify-installed-#{role}", "elixir", [
          Path.join(@root, "ops/detached_artifacts.exs"),
          "installed",
          inputs,
          Path.join(lab.installed_consumers, role),
          role,
          output
        ])

        read(output)
      end

    record(%{
      installed_artifacts: installed,
      artifact_manifest_sha256: verified["manifest_sha256"],
      registry: verified["registry"],
      registry_origin: %{kind: registry["kind"], url: registry["url"]}
    })
  end

  defp record_source_identity!(lab) do
    env = lab.env
    client = lab.client
    # Record hashes/coordinates, never raw selector content (which could contain
    # embedded credentials). Git status is recorded only if a real repo exists.
    identities =
      for repo <- ~w(weld med_ex med_fabric),
          path = if(repo == "med_fabric", do: @root, else: Path.join(Path.dirname(@root), repo)),
          File.exists?(Path.join(path, ".git")),
          into: %{} do
        {repo,
         %{
           head: capture!("git", ["rev-parse", "HEAD"], path, env),
           dirty: capture!("git", ["status", "--porcelain"], path, env) != ""
         }}
      end

    locks =
      Path.wildcard(Path.join(@root, "**/mix.lock"))
      |> Enum.reject(fn p ->
        Enum.any?(Path.split(Path.relative_to(p, @root)), &(&1 in ["deps", "_build"]))
      end)

    selection = Path.join(@root, ".mix_sources.json")

    record(%{
      seed: client["seed"],
      source_identities: identities,
      dependency_selection_sha256:
        if(File.regular?(selection), do: sha(File.read!(selection)), else: nil),
      dependency_lock_sha256: Map.new(locks, &{Path.relative_to(&1, @root), sha(File.read!(&1))}),
      service_versions: %{
        elixir: capture!("elixir", ["--version"], @root, env),
        postgres: capture!("postgres", ["--version"], @root, env)
      }
    })
  end

  defp at(lab, path), do: Path.join(lab.dir, path)

  defp save(path, value) do
    temp = path <> ".tmp-" <> Demo.token(6)
    File.write!(temp, JSON.encode_to_iodata!(value), [:exclusive])
    File.chmod!(temp, 0o600)
    File.rename!(temp, path)
  end

  defp write_report!(path, value) do
    File.mkdir_p!(Path.dirname(path))
    save(path, value)
  end

  defp capture!(command, args, cwd, env, timeout \\ "8") do
    # timeout also bounds psql calls used in readiness polling.
    case System.cmd("timeout", [timeout, command | args],
           cd: cwd,
           env:
             Enum.to_list(Map.merge(Map.new(System.get_env(), fn {k, _} -> {k, nil} end), env)),
           stderr_to_stdout: true
         ) do
      {out, 0} -> String.trim(out)
      {output, code} -> raise("#{command} exited #{code}: #{String.trim(output)}")
    end
  end

  defp sql!(lab, statement, timeout \\ "8"),
    do:
      capture!(
        "psql",
        ["-XAt", "-v", "ON_ERROR_STOP=1", "-c", statement],
        @root,
        lab.env,
        timeout
      )

  defp sql_ready?(lab) do
    sql!(lab, "SELECT current_setting('data_directory')") == at(lab, "pgdata")
  rescue
    RuntimeError -> false
  end

  defp request(method, url, headers \\ [], body \\ nil) do
    mime =
      Enum.find_value(headers, "application/json", fn {k, v} -> if k == "content-type", do: v end)

    headers = Enum.reject(headers, fn {k, _} -> k == "content-type" end)
    headers = Enum.map(headers, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)

    request =
      if body == nil,
        do: {to_charlist(url), headers},
        else: {to_charlist(url), headers, to_charlist(mime), JSON.encode!(body)}

    case :httpc.request(
           method,
           request,
           [timeout: 35_000, connect_timeout: 2_000, autoredirect: true],
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, _, body}} -> {status, body}
      {:error, reason} -> raise("HTTP transport failed: #{inspect(elem_or_self(reason))}")
    end
  end

  defp elem_or_self(value) when is_tuple(value), do: elem(value, 0)
  defp elem_or_self(value), do: value

  defp get!(url) do
    {status, bytes} = request(:get, url)
    check!(status == 200, "Unexpected HTTP status #{status}")
    bytes
  end

  defp hapi!(lab) do
    e = hd(lab.cfg["encounters"])
    base = String.trim_trailing(e["destination"], "/")
    uri = verify_hapi_origin!(base)
    if is_nil(System.get_env("FHIR_BASE_URL")), do: start_hapi_container!(lab, uri.port)

    cap =
      ProcessLab.wait!(
        fn ->
          try do
            base |> Kernel.<>("/metadata") |> get!() |> JSON.decode!()
          rescue
            _ -> false
          end
        end,
        120_000,
        nil,
        "HAPI R4 capability"
      )

    check!(String.starts_with?(cap["fhirVersion"], "4.0"), "FHIR R4 required")
    update(:service_versions, &Map.put(&1, :hapi, cap["software"]))

    device = %{
      "status" => "active",
      "deviceName" => [%{"name" => "Synthetic PLXS fixture", "type" => "user-friendly-name"}]
    }

    resources = [
      {e["patient_ref"], %{}},
      {e["encounter_ref"],
       %{
         "status" => "in-progress",
         "class" => %{
           "system" => "http://terminology.hl7.org/CodeSystem/v3-ActCode",
           "code" => "AMB"
         },
         "subject" => %{"reference" => e["patient_ref"]}
       }},
      {"Device/synthetic-plx", device}
    ]

    Enum.each(resources, &seed_hapi!(base, &1, device))

    %{
      lab
      | cfg:
          Map.update!(lab.cfg, "encounters", fn [first | rest] ->
            [Map.put(first, "destination", base) | rest]
          end)
    }
  end

  defp verify_hapi_origin!(base) do
    uri = URI.parse(base)

    check!(
      uri.scheme == "http" and uri.host in ["localhost", "127.0.0.1", "::1"] and
        is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment),
      "Use a dedicated loopback synthetic HAPI endpoint"
    )

    uri
  end

  defp start_hapi_container!(lab, port) do
    name = "fabric-hapi-#{Demo.token(8)}"
    Process.put(:mf_hapi_container, name)

    launch!(lab, "hapi", "docker", [
      "run",
      "--rm",
      "--name",
      name,
      "-p",
      "127.0.0.1:#{port}:8080",
      System.get_env("MF_HAPI_IMAGE", "hapiproject/hapi:v7.6.0")
    ])
  end

  defp seed_hapi!(base, {ref, attrs}, device) do
    [type, id] = String.split(ref, "/")

    {status, _} =
      request(
        :put,
        base <> "/" <> ref,
        [{"if-none-match", "*"}, {"content-type", "application/fhir+json"}],
        Map.merge(attrs, %{"resourceType" => type, "id" => id})
      )

    if type == "Device" and status == 412 do
      check!(
        JSON.decode!(get!(base <> "/" <> ref))["deviceName"] == device["deviceName"],
        "Foreign synthetic device"
      )
    else
      check!(status in [200, 201], "FHIR fixture seed returned #{status}")
    end
  end

  defp launch!(lab, name, exe, args, cwd \\ @root, env \\ nil),
    do: ProcessLab.launch!(name, exe, args, cwd, env || lab.env)

  defp run!(lab, name, exe, args, cwd \\ @root, env \\ nil, timeout \\ 180_000),
    do: ProcessLab.run!(name, exe, args, cwd, env || lab.env, timeout)

  defp log_contains?(child, text),
    do: File.regular?(child.log) and String.contains?(File.read!(child.log), text)

  # Host root is unmapped in an unprivileged user namespace. Build the
  # artifact's ancestor chain inside that namespace and mount other paths read-only.
  defp sandbox_root(lab_dir) do
    lab_dir
    |> Path.split()
    |> Enum.reduce({[], nil}, fn
      "/", {args, nil} ->
        {args, "/"}

      name, {args, parent} ->
        siblings =
          if parent in ["/tmp", "/var/tmp"] do
            []
          else
            (File.ls!(parent) -- [name])
            |> Enum.sort()
            |> Enum.flat_map(&sandbox_sibling(Path.join(parent, &1)))
          end

        next = Path.join(parent, name)
        {args ++ siblings ++ ["--dir", next], next}
    end)
    |> elem(0)
  end

  defp sandbox_sibling(path) when path in ["/dev", "/proc"], do: []

  defp sandbox_sibling(path) do
    case File.lstat(path) do
      {:ok, %{type: :symlink}} -> ["--symlink", File.read_link!(path), path]
      {:ok, %{type: type}} when type in [:regular, :directory] -> ["--ro-bind", path, path]
      _ -> []
    end
  end

  defp isolate!(lab, role, exe, args, config, env \\ nil) do
    cwd =
      if lab.installed_consumers,
        do: Path.join(lab.installed_consumers, role),
        else: Path.join([@root, "apps", role])

    base =
      ["--die-with-parent", "--unshare-pid"] ++
        sandbox_root(lab.dir) ++
        [
          "--dev-bind",
          "/dev",
          "/dev",
          "--proc",
          "/proc",
          "--bind",
          cwd,
          cwd,
          "--tmpfs",
          lab.dir,
          "--dir",
          at(lab, "runtime-tmp"),
          "--tmpfs",
          at(lab, "runtime-tmp"),
          "--setenv",
          "TMPDIR",
          at(lab, "runtime-tmp")
        ]

    mounts = role_mounts(lab, role, config) ++ runner_mounts(role)
    env = role_environment(lab, role, env)

    # Check the mounted namespace, not just the intended mount list. The
    # marker is emitted by the same owned process before it execs the app.
    proof =
      if role == "exam",
        do: "test -r \"$1/server.json\"",
        else: """
        test ! -e "$1/server.json" && test ! -e "$1/artifact" && test ! -e "$1/pgdata" &&
        test ! -e "$1/postgres.credential" && test ! -e "$1/key.pem" &&
        test -z "${PGPASSWORD-}${DATABASE_URL-}${FHIR_BASE_URL-}" &&
        if [ "$2" = preview ]; then test ! -e "$1/spool" && test -r "$1/preview.credential";
        else test ! -e "$1/preview.credential"; fi
        """

    script =
      proof <>
        "\nstatus=$?; [ \"$status\" -eq 0 ] || exit 71; echo \"Role isolation verified: $2\"; shift 2; exec \"$@\""

    launch!(
      lab,
      role <> "-" <> Path.basename(exe),
      "bwrap",
      base ++
        mounts ++
        ["--remount-ro", "/", "--", "sh", "-c", script, "lab-role", lab.dir, role, exe | args],
      cwd,
      env
    )
  end

  # Detached qualification worktrees can live in /tmp or /var/tmp, whose
  # unrelated siblings are deliberately hidden. Mount only the lab scripts
  # each role needs, at their original paths (including relative requires).
  defp runner_mounts(role) do
    scripts =
      case role do
        "exam" ->
          ~w(ops/run_exam.exs ops/handheld/fault_build.exs ops/handheld/cold_reconnect_seed.exs)

        "handheld" ->
          ~w(apps/handheld/integration/local_monitor_fault.exs apps/handheld/integration/network_denials.exs ops/handheld/soak_client.exs ops/handheld/cold_reconnect_client.exs)

        "preview" ->
          []
      end

    Enum.flat_map(scripts, fn script ->
      path = Path.join(@root, script)
      ["--ro-bind", path, path]
    end)
  end

  defp role_mounts(lab, role, config) do
    {files, dirs} =
      case role do
        "exam" ->
          {~w(server.json exam.json encounters.json exam-database.credential exam-cookie.credential cert.pem key.pem device.credential secondary.credential preview.credential),
           ~w(artifact qualification)}

        "preview" ->
          {["preview.credential", "preview.json"], []}

        "handheld" ->
          cfg = read(config)
          spool = "spool/" <> cfg["acquisition"]
          File.mkdir_p!(at(lab, spool))
          File.chmod!(at(lab, spool), 0o700)

          {[Path.relative_to(config, lab.dir), "ca.pem", Path.basename(cfg["credential_file"])],
           [spool]}
      end

    Enum.flat_map(dirs, fn n ->
      p = at(lab, n)
      ["--dir", p, "--bind", p, p]
    end) ++
      Enum.flat_map(files, fn n ->
        p = at(lab, n)
        ["--ro-bind", p, p]
      end)
  end

  defp role_environment(lab, role, env) do
    env = env || lab.env
    env = if lab.installed_consumers, do: Map.put(env, "MIX_ENV", "prod"), else: env

    env = installed_exam_env(lab, role, env)

    if role == "exam",
      do: env,
      else:
        Map.reject(env, fn {key, _} ->
          String.starts_with?(key, ["PG", "DATABASE_", "FHIR_"]) or
            (String.starts_with?(key, "MF_") and
               not (role == "preview" and key == "MF_PREVIEW_CONFIG"))
        end)
  end

  defp installed_exam_env(%{installed_consumers: installed} = lab, "exam", env)
       when not is_nil(installed),
       do: Map.put(env, "MF_EXAM_CONFIG", at(lab, "exam.json"))

  defp installed_exam_env(_, _, env), do: env

  defp start_preview!(lab) do
    cfg = Map.put(lab.cfg, "preview_url", "http://127.0.0.1:#{lab.cfg["preview_port"]}")

    env = Map.put(lab.env, "MF_PREVIEW_CONFIG", at(lab, "preview.json"))

    preview =
      isolate!(
        lab,
        "preview",
        "mix",
        [
          "run",
          "--no-halt",
          "-e",
          "IO.puts(\"Synthetic preview ready\")"
        ],
        nil,
        env
      )

    ProcessLab.wait!(
      fn ->
        log_contains?(preview, "Synthetic preview ready") and tcp_ready?(cfg["preview_port"])
      end,
      30_000,
      preview,
      "Preview listener"
    )

    check!(
      log_contains?(preview, "Role isolation verified: preview"),
      "Preview isolation proof missing"
    )

    record(%{preview_role_isolation_verified: true})
    %{lab | cfg: cfg, preview: preview}
  end

  defp tcp_ready?(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 300) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      _ ->
        false
    end
  end

  defp fault_build(lab, enabled) when lab.fault_build? == enabled, do: lab

  defp fault_build(lab, enabled) do
    ProcessLab.kill!(lab.server)
    cfg = Map.put(lab.cfg, "qualification_fault_build", if(enabled, do: at(lab, "qualification")))
    lab = %{lab | cfg: cfg, fault_build?: enabled}
    save(at(lab, "server.json"), cfg)
    lab |> start_server!() |> login!()
  end

  defp write_exam_config!(lab) do
    cfg = lab.cfg
    database = at(lab, "exam-database.credential")
    cookie = at(lab, "exam-cookie.credential")

    for {path, value} <- [{database, cfg["database_url"]}, {cookie, cfg["cookie_secret"]}] do
      File.write!(path, value)
      File.chmod!(path, 0o600)
    end

    save(at(lab, "exam.json"), %{
      deployment_uuid: cfg["deployment_uuid"],
      encounters_file: at(lab, "encounters.json"),
      database_url_file: database,
      secret_key_base_file: cookie,
      artifact_dir: cfg["artifact_dir"],
      http_port: cfg["http_port"],
      device_tls_port: cfg["tls_port"],
      device_tls_certfile: cfg["cert"],
      device_tls_keyfile: cfg["key"],
      preview_url: cfg["preview_url"],
      preview_credential_file: cfg["preview_credential_file"]
    })
  end

  defp start_server!(lab) do
    save(at(lab, "encounters.json"), lab.cfg["encounters"])
    write_exam_config!(lab)

    server =
      isolate!(
        lab,
        "exam",
        "mix",
        [
          "run",
          "--no-start",
          "--no-halt",
          Path.join(@root, "ops/run_exam.exs"),
          "--config",
          at(lab, "server.json")
        ],
        nil
      )

    ProcessLab.wait!(
      fn -> log_contains?(server, "Synthetic exam ready") end,
      45_000,
      server,
      "Exam"
    )

    %{lab | server: server}
  end

  defp login!(lab) do
    e = hd(lab.cfg["encounters"])
    base = "http://localhost:#{lab.cfg["http_port"]}/encounters/#{e["exam"]}"
    page = get!(base <> "?" <> URI.encode_query(%{"key" => e["clinician_key"]}))
    [tag] = Regex.run(~r/<meta\b[^>]*name=["']csrf-token["'][^>]*>/i, page)
    [_, csrf] = Regex.run(~r/content=["']([^"']+)["']/i, tag)
    Map.merge(lab, %{base: base, csrf: csrf})
  end

  defp action!(lab, id, action, fields \\ %{}, expected \\ 200) do
    {status, _} = action_response(lab, id, action, fields)
    check!(status == expected, "#{action} returned #{status}, expected #{expected}")
  end

  defp action_response(lab, id, action, fields) do
    request(
      :post,
      lab.base <>
        if(action == "deliver",
          do: "/observations/#{id}/deliver",
          else: "/acquisitions/#{id}/action"
        ),
      [{"x-csrf-token", lab.csrf}],
      fields
      |> Map.put("action", action)
      |> then(fn body ->
        if action == "review",
          do: Map.put_new(body, "request_id", sha(JSON.encode!(body))),
          else: body
      end)
    )
  end

  defp client!(lab, profile, name, settings) do
    cfg =
      Map.merge(
        lab.client,
        Map.merge(
          %{
            "acquisition" =>
              name <> "-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower),
            "preview" => lab.preview?
          },
          settings
        )
      )

    save(at(lab, cfg["acquisition"] <> ".json"), cfg)
    {cfg, run_client!(lab, cfg, profile)}
  end

  defp run_client!(lab, cfg, profile) do
    path = at(lab, cfg["acquisition"] <> ".json")
    result_path = at(lab, "spool/#{cfg["acquisition"]}/result.json")
    previous_result = File.stat(result_path)

    entry =
      cond do
        cfg["local_monitor_fault"] ->
          [Path.join(@root, "apps/handheld/integration/local_monitor_fault.exs")]

        cfg["soak_timings"] ->
          [Path.join(@root, "ops/handheld/soak_client.exs")]

        true ->
          ["-e", "MedFabric.Handheld.CLI.main(System.argv())"]
      end

    isolate!(
      lab,
      "handheld",
      "mix",
      ["run"] ++
        entry ++
        [
          "--",
          "--config",
          path,
          "--scenario",
          profile
        ],
      path
    )
    |> Map.put(:result, {result_path, previous_result})
  end

  defp manifest!(lab, cfg) do
    root = at(lab, "artifact/acquisitions-v4/" <> sha(cfg["acquisition"]))

    digest =
      sql!(
        lab,
        "SELECT digest FROM acquisition_manifests WHERE acquisition_id='#{cfg["acquisition"]}'"
      )

    check!(Regex.match?(~r/^[0-9a-f]{64}$/, digest), "Missing promoted manifest identity")
    bytes = File.read!(Path.join(root, digest <> ".manifest.mej1"))
    check!(sha(bytes) == digest, "Manifest DB digest differs")

    {root, digest, JSON.decode!(bytes)}
  end

  defp count!(lab, table, where),
    do: sql!(lab, "SELECT count(*) FROM #{table} WHERE #{where}") |> integer()

  defp fault_seam(lab, name), do: at(lab, "qualification/#{name}.armed")
  defp reached(path), do: String.replace_suffix(path, ".armed", ".reached")
  defp arm!(path), do: File.write!(path, "", [:exclusive])

  defp outage!(lab, fun) do
    path = at(lab, "outage")
    arm!(path)

    try do
      fun.()
    after
      File.rm!(path)
    end
  end

  defp apply_monitor_gain!(lab, id, child, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    apply_monitor_gain_attempt!(lab, id, child, deadline, 3)
  end

  defp apply_monitor_gain_attempt!(lab, id, child, deadline, attempts) do
    ProcessLab.wait!(
      fn ->
        case action_response(lab, id, "monitor_gain", %{"gain" => "half"}) do
          {200, _} -> true
          {503, "Control busy"} -> false
          {status, _} -> raise "Monitor gain returned #{status}, expected 200"
        end
      end,
      max(0, deadline - System.monotonic_time(:millisecond)),
      child,
      "monitor command admission"
    )

    outcome =
      ProcessLab.wait!(
        fn ->
          case sql!(lab, """
               SELECT CASE
                 WHEN c.state = 'applied' THEN 'applied'
                 WHEN c.state = 'rejected' AND c.result->>'reason' = 'expired_before_dispatch'
                   AND c.request->>'generation' <> s.generation::text THEN 'superseded'
                 WHEN c.state = 'rejected' THEN 'rejected'
                 ELSE 'pending'
               END
               FROM device_commands c JOIN acquisition_sessions s ON s.id = c.acquisition_id
               WHERE c.acquisition_id = '#{id}'
               ORDER BY c.updated_at DESC LIMIT 1
               """) do
            status when status in ["applied", "superseded", "rejected"] -> status
            _ -> false
          end
        end,
        max(0, deadline - System.monotonic_time(:millisecond)),
        child,
        "applied monitor command"
      )

    case outcome do
      "applied" ->
        :ok

      "superseded" when attempts > 1 ->
        apply_monitor_gain_attempt!(lab, id, child, deadline, attempts - 1)

      other ->
        raise "Monitor gain command did not apply: #{other}"
    end
  end

  defp command_and_stall!(lab, cfg, child) do
    id = cfg["acquisition"]

    ProcessLab.wait!(
      fn -> count!(lab, "stream_attempts", "acquisition_id='#{id}'") == 2 end,
      30_000,
      child,
      "paired admission"
    )

    viewer =
      if lab.preview? do
        ready = at(lab, "viewer.ready")

        viewer =
          launch!(lab, "rtc-viewer", "node", [
            Path.join(@root, "ops/handheld/monitor_viewer.mjs"),
            at(lab, "server.json"),
            id,
            ready
          ])

        ProcessLab.wait!(fn -> File.regular?(ready) end, 45_000, viewer, "actual preview media")
        viewer
      end

    apply_monitor_gain!(lab, id, child, 30_000)

    armed = fault_seam(lab, "writer_stall.ecg")
    arm!(armed)
    ProcessLab.wait!(fn -> File.regular?(reached(armed)) end, 30_000, child, "ECG writer stall")

    counters = fn ->
      {sql!(
         lab,
         "SELECT coalesce(max((receipt->>'journal_generation')::bigint),0) FROM stream_attempts WHERE acquisition_id='#{id}' AND stream='audio'"
       )
       |> integer(),
       sql!(
         lab,
         "SELECT floor(extract(epoch FROM expires_at)*1000)::bigint FROM acquisition_sessions WHERE id='#{id}'"
       )
       |> integer()}
    end

    {audio, beats} = counters.()

    Process.sleep(2_000)
    {new_audio, new_beats} = counters.()
    File.rm!(reached(armed))
    check!(new_audio > audio and new_beats > beats, "Audio or control stalled with ECG")

    record(%{
      sibling_stall_audio_receipts: new_audio - audio,
      sibling_stall_lease_extension_ms: new_beats - beats
    })

    if viewer do
      ProcessLab.kill!(lab.preview)
      ProcessLab.await_success!(viewer, 15_000)
      record(%{preview_os_process_killed: true})
      start_preview!(lab)
    else
      lab
    end
  end

  defp paired_case!(lab, name, settings, fault \\ nil) do
    IO.puts("Paired fixture: #{name}")
    lab = fault_build(lab, not is_nil(fault) or name in ["baseline", @command_suite])
    armed = if fault, do: fault_seam(lab, fault)
    if armed, do: arm!(armed)
    {cfg, child} = client!(lab, "paired_exam", name, settings)

    paired_device_faults!(lab, name, cfg, child)

    lab = paired_baseline!(lab, name, cfg, child)
    {lab, staged} = apply_paired_fault!(lab, armed, fault, cfg, child)

    ProcessLab.await_success!(child, 180_000)

    {root, digest, manifest} = manifest!(lab, cfg)

    result =
      Oracle.verify!(lab.dir, cfg, root, manifest)
      |> Map.merge(%{
        manifest_digest: digest,
        manifest_path: Path.relative_to(Path.join(root, digest <> ".manifest.mej1"), lab.dir)
      })

    result = verify_frozen_input!(lab, cfg, staged, result)

    result =
      Map.put(
        result,
        :executable_kind,
        if(lab.fault_build?, do: "instrumented-test-build", else: "installed-candidate")
      )

    if name == "baseline", do: verify_baseline!(lab, cfg, manifest, result)

    result =
      if name == @command_suite do
        verify_command_recovery!(lab, cfg, manifest)
        Map.put(result, :command_outcome_reconciled, true)
      else
        result
      end

    verify_review!(lab, cfg, name, digest, manifest, result)
  end

  defp paired_device_faults!(lab, name, cfg, child) do
    if cfg["local_monitor_fault"] == "stop", do: stop_monitor_fault!(lab, cfg, child)
    if name == "spool-capacity", do: exhaust_source_quota!(lab, cfg, child)
    if name == @command_suite, do: lose_command_result!(lab, cfg, child)
  end

  defp verify_frozen_input!(lab, cfg, staged, result) do
    if staged do
      frozen =
        sql!(
          lab,
          "SELECT digest,encode(bytes,'hex') FROM acquisition_frozen_inputs WHERE acquisition_id='#{cfg["acquisition"]}'"
        )

      check!(staged == frozen, "Immutable frozen input changed across restart")
      Map.put(result, :frozen_bytes_preserved, true)
    else
      result
    end
  end

  defp verify_review!(lab, cfg, name, digest, manifest, result) do
    choice = review_choice(manifest, name)
    id = cfg["acquisition"]
    action!(lab, id, "review", %{"digest" => String.duplicate("0", 64), "choice" => choice}, 409)
    action!(lab, id, "review", %{"digest" => digest, "choice" => choice})
    action!(lab, id, "review", %{"digest" => digest, "choice" => choice})

    action!(
      lab,
      id,
      "review",
      %{"digest" => digest, "choice" => Map.put(choice, "note", "Conflicting immutable edit")},
      409
    )

    result = Map.put(result, :review_decision, choice["decision"])

    result =
      if lab.preview? and name in ["baseline", "source-gap"] do
        run!(lab, "paired-review-ui", "node", [
          Path.join(@root, "ops/handheld/paired_review.mjs"),
          at(lab, "server.json"),
          id,
          choice["decision"]
        ])

        Map.put(result, :browser_review_verified, true)
      else
        result
      end

    append(:review_revisions, digest)
    scenario(name, result)
    {lab, result}
  end

  defp paired_baseline!(lab, "baseline", cfg, child) do
    lab = command_and_stall!(lab, cfg, child)
    outage!(lab, fn -> Process.sleep(10_000) end)
    lab
  end

  defp paired_baseline!(lab, _name, _cfg, _child), do: lab

  defp exhaust_source_quota!(lab, cfg, child) do
    id = cfg["acquisition"]

    ProcessLab.wait!(
      fn ->
        sql!(
          lab,
          "SELECT count(*) FROM stream_attempts WHERE acquisition_id='#{id}' AND (receipt->>'durable_sequence')::bigint>0"
        ) == "2"
      end,
      15_000,
      child,
      "durable source admission before real network outage"
    )

    source = at(lab, "spool/#{id}/audio/source.json")

    outage!(lab, fn ->
      ProcessLab.wait!(
        fn -> source_quota_exhausted?(source) end,
        18_000,
        child,
        "actual bounded audio quota exhaustion"
      )
    end)

    record(%{
      source_quota_exhausted: true,
      audio_quota_bytes: cfg["spool_limits"]["audio"],
      failure_mechanism: "real_network_outage_with_declared_per_stream_quota"
    })
  end

  defp source_quota_exhausted?(source) do
    case File.read(source) do
      {:ok, bytes} ->
        state = JSON.decode!(bytes)
        state["done"] == true and state["interruption"] == "spool_full"

      _ ->
        false
    end
  end

  defp stop_monitor_fault!(lab, cfg, child) do
    marker = at(lab, "spool/#{cfg["acquisition"]}/monitor-fault.json")

    ProcessLab.wait!(
      fn -> File.regular?(marker) end,
      25_000,
      child,
      "durable progress with monitor suspended"
    )

    apply_monitor_gain!(lab, cfg["acquisition"], child, 15_000)

    record(%{independent_command_applied_with_monitor_stalled: true})
    dir = Path.dirname(marker)
    File.write!(Path.join(dir, "check-monitor-queue"), "")

    ProcessLab.wait!(
      fn -> File.exists?(Path.join(dir, "monitor-queue-checked")) end,
      5_000,
      child,
      "bounded monitor backlog after command reconciliation"
    )

    action!(lab, cfg["acquisition"], "stop")
  end

  defp apply_paired_fault!(lab, armed, _fault, _cfg, _child) when armed in [nil, false],
    do: {lab, nil}

  defp apply_paired_fault!(lab, armed, fault, cfg, child) do
    ProcessLab.wait!(fn -> File.regular?(reached(armed)) end, 30_000, child, "fault #{fault}")

    staged =
      if fault in ["manifest_install.all", "db_completion.all"] do
        frozen =
          sql!(
            lab,
            "SELECT digest,encode(bytes,'hex') FROM acquisition_frozen_inputs WHERE acquisition_id='#{cfg["acquisition"]}'"
          )

        [digest, encoded] = String.split(frozen, "|")

        check!(
          sha(Base.decode16!(encoded, case: :mixed)) == digest,
          "Frozen input digest differs"
        )

        frozen
      end

    # The checkpoint is outside every SQL transaction. Kill the real Exam VM
    # at the physical seam; PostgreSQL remains independently observable.
    ProcessLab.kill!(lab.server)
    File.rm!(reached(armed))
    {lab |> start_server!() |> login!(), staged}
  end

  defp verify_baseline!(lab, cfg, manifest, result) do
    checks = Map.values(result.clock_holdouts)

    check!(
      Enum.all?(checks, &(&1.tested > 0 and &1.violations == 0)),
      "Clock holdout not bounded or outside interval"
    )

    record(
      Map.take(result, [
        :raw_payload_digests,
        :oracle_payload_digests,
        :duplicate_logical_frames
      ])
    )

    record(%{clock_holdout_violations: 0})
    record(Oracle.monitor!(lab.dir, cfg, manifest))
  end

  defp review_choice(_, "spool-capacity"),
    do: %{"decision" => "reject", "note" => "Verified synthetic interruption", "metrics" => []}

  defp review_choice(_, "source-reset"),
    do: %{"decision" => "repeat", "note" => "Verified synthetic interruption", "metrics" => []}

  defp review_choice(manifest, name) do
    stream =
      if manifest["streams"]["audio"]["index"]["segments"] != [], do: "audio", else: "ecg"

    case manifest["streams"][stream]["index"]["segments"] do
      [] ->
        %{"decision" => "reject", "note" => "No verified samples", "metrics" => []}

      [first | rest] ->
        last =
          case rest do
            [next | _] when name == "baseline" -> next
            _ -> first
          end

        %{
          "decision" => if(manifest["defects"] == [], do: "complete", else: "partial"),
          "note" => "Synthetic review",
          "ranges" => [
            %{
              "stream" => stream,
              "first" => first["first_sample"],
              "end" => last["end_sample"]
            }
          ],
          "metrics" => [],
          "acknowledged" => manifest["defects"]
        }
    end
  end

  defp await_soak!(lab, cfg, child, started, file) do
    key = make_ref()
    children = Enum.reject(ProcessLab.children(), &(&1.name == "initdb"))
    take_sample = fn previous -> soak_sample(lab, cfg, started, children, previous) end
    baseline = take_sample.(nil)
    :ok = Soak.append!(file, baseline)
    Process.send_after(self(), {key, baseline, %{}}, Soak.interval_ms())

    deadline = started + (cfg["seconds"] + 120) * 1000
    result = soak_loop(lab, cfg, child, key, file, take_sample, deadline)

    case result do
      {:exited, status} ->
        {status, []}

      {:stopped, failures} ->
        IO.puts(:stderr, "Soak stopped on performance guardrail: #{JSON.encode!(failures)}")
        {ProcessLab.stop!(child, "TERM"), failures}
    end
  end

  defp soak_loop(lab, cfg, child, key, file, take_sample, deadline) do
    case ProcessLab.status(child) do
      nil ->
        remaining = deadline - System.monotonic_time(:millisecond)
        check!(remaining > 0, "Deadline expired: soak capture and seal")

        receive do
          {^key, previous, streaks} ->
            point = take_sample.(previous)
            :ok = Soak.append!(file, point)
            Soak.print(point)
            {streaks, failures} = Soak.assess(point, streaks)

            if failures == [] do
              reconnect_observation!(lab, cfg, point)
              Process.send_after(self(), {key, point, streaks}, Soak.interval_ms())
              soak_loop(lab, cfg, child, key, file, take_sample, deadline)
            else
              {:stopped, Enum.map(failures, &Map.put(&1, :first_breach_ms, point.elapsed_ms))}
            end

          message ->
            ProcessLab.observe(message)
            soak_loop(lab, cfg, child, key, file, take_sample, deadline)
        after
          remaining -> raise "Deadline expired: soak capture and seal"
        end

      status ->
        :ok = Soak.append!(file, %{take_sample.(nil) | phase: "client_exited"})
        {:exited, status}
    end
  end

  defp reconnect_observation!(lab, cfg, point) do
    at = Process.get(:mf_reconnect_at)
    previous = report().scenarios["soak"][:forced_reconnect]

    cond do
      is_nil(at) ->
        :ok

      is_nil(previous) and is_integer(point.capture_ms) and point.capture_ms >= at * 1000 ->
        observe_outage!(lab, cfg, point, at)

      is_map(previous) and previous.status == "pending" ->
        observe_replay!(lab, cfg, point, previous)

      true ->
        :ok
    end
  end

  defp observe_outage!(lab, cfg, point, at) do
    before = reconnect_coordinates(lab, cfg, false)
    wall_start = System.system_time(:millisecond)
    save(at(lab, "qualification/forced-outage.json"), %{started_at_ms: wall_start})
    start = System.monotonic_time(:millisecond)

    during =
      outage!(lab, fn ->
        # An explicit 1.1-second transport outage covers one persisted source
        # watermark interval while capture remains in its original processes.
        receive do
          :mf_lab_interrupt -> raise "Acceptance interrupted during reconnect"
        after
          1100 -> :ok
        end

        reconnect_coordinates(lab, cfg, true)
      end)

    elapsed = System.monotonic_time(:millisecond) - start

    data = %{
      at_seconds: at,
      capture_ms: point.capture_ms,
      started_at_ms: wall_start,
      outage_ms: elapsed,
      mechanism: "owned_tls_proxy_disconnect",
      executable_kind: "installed-candidate",
      before: before,
      during: during,
      after: nil,
      status: "pending",
      settled_capture_ms: nil,
      replay_elapsed_ms: nil,
      first_failure: nil,
      source_continued:
        Enum.all?(~w(audio ecg), fn role ->
          during[role].produced_watermark > before[role].produced_watermark
        end)
    }

    data =
      if data.source_continued,
        do: data,
        else: %{
          data
          | first_failure: %{
              capture_ms: point.capture_ms,
              reason: "source_stalled_during_outage"
            }
        }

    update_soak_reconnect(data)
    check!(data.source_continued, "Source capture did not advance during forced reconnect")
  end

  defp observe_replay!(lab, cfg, point, previous) do
    after_open = reconnect_coordinates(lab, cfg, false)

    settled =
      Enum.all?(~w(audio ecg), fn role ->
        after_open[role].generation > previous.before[role].generation and
          after_open[role].confirmed_wire >= previous.during[role].local_spooled_lower_bound
      end)

    late = point.capture_ms - previous.capture_ms > @reconnect_budget_ms

    if late do
      update_soak_reconnect(%{
        previous
        | first_failure: %{capture_ms: point.capture_ms, reason: "replay_deadline"}
      })

      raise "Forced reconnect failed to replay both streams within 20 seconds"
    end

    if settled do
      update_soak_reconnect(%{
        previous
        | after: after_open,
          status: "complete",
          settled_capture_ms: point.capture_ms,
          replay_elapsed_ms: point.capture_ms - previous.capture_ms
      })
    else
      check!(
        point.capture_ms - previous.capture_ms <= @reconnect_budget_ms,
        "Forced reconnect failed to replay both streams within 20 seconds"
      )
    end
  end

  defp update_soak_reconnect(value) do
    scenario("soak", Map.put(report().scenarios["soak"], :forced_reconnect, value))
  end

  defp reconnect_coordinates(lab, cfg, quiescent_transport?) do
    projected =
      sql!(lab, """
      SELECT json_object_agg(stream, json_build_object('generation',generation,
        'durable_sample',coalesce(receipt->>'durable_sample','0')))
      FROM (SELECT DISTINCT ON (stream) stream,generation,receipt FROM stream_attempts
        WHERE acquisition_id='#{cfg["acquisition"]}' ORDER BY stream,generation DESC) a
      """)
      |> JSON.decode!()

    for role <- ~w(audio ecg), into: %{} do
      root = at(lab, "spool/#{cfg["acquisition"]}/#{role}")
      produced = read(Path.join(root, "source.json"))["sample"]
      wire = read(Path.join(root, "ack.json"))["receipt"]["durable_sample"] |> integer()
      local = if quiescent_transport?, do: Oracle.restart_cutoff!(root), else: wire

      {role,
       %{
         produced_watermark: produced,
         local_spooled_lower_bound: local,
         local_spool_observed: quiescent_transport?,
         confirmed_wire: wire,
         server_durable: integer(projected[role]["durable_sample"]),
         generation: projected[role]["generation"]
       }}
    end
  end

  defp soak_sample(lab, cfg, started, children, previous) do
    root = at(lab, "spool/" <> cfg["acquisition"])
    elapsed = System.monotonic_time(:millisecond) - started
    Soak.sample(root, cfg["seconds"], elapsed, previous, children, fn -> soak_postgres(lab) end)
  end

  defp soak_postgres(lab) do
    sql!(
      lab,
      """
      SELECT json_build_object(
        'activity', (SELECT coalesce(json_agg(a), '[]') FROM (
          SELECT state, wait_event_type, wait_event, count(*)
          FROM pg_stat_activity
          WHERE datname = current_database() AND pid <> pg_backend_pid()
          GROUP BY 1,2,3
        ) a),
        'commits', xact_commit, 'rollbacks', xact_rollback, 'deadlocks', deadlocks,
        'temp_bytes', temp_bytes, 'blocks_read', blks_read, 'blocks_hit', blks_hit)
      FROM pg_stat_database WHERE datname = current_database()
      """,
      "2"
    )
    |> JSON.decode!()
  rescue
    _ -> nil
  end

  # The capture already failed. Retain available viewer evidence even if it
  # exited early, timed out, or never produced a complete metrics file.
  defp stopped_preview(viewer, stop, metrics) do
    status =
      try do
        File.write!(stop, "capture stopped\n", [:exclusive])
        ProcessLab.await!(viewer, 10_000)
      rescue
        _ in [File.Error, RuntimeError] -> ProcessLab.status(viewer)
      end

    with {:ok, bytes} <- File.read(metrics),
         {:ok, snapshot} when is_map(snapshot) <- JSON.decode(bytes) do
      Map.put(snapshot, "viewer_exit", status)
    else
      _ -> %{"enabled" => true, "viewer_exit" => status, "metrics_available" => false}
    end
  end

  defp finish_soak_preview(nil, _stop, _metrics, _failed), do: %{"enabled" => false}

  defp finish_soak_preview(viewer, stop, metrics, true),
    do: stopped_preview(viewer, stop, metrics)

  defp finish_soak_preview(viewer, stop, metrics, false) do
    File.write!(stop, "capture complete\n", [:exclusive])
    ProcessLab.await_success!(viewer, 10_000)
    read(metrics)
  end

  defp drain_collector(path) do
    File.write!(path <> ".drain", "terminal drain\n", [:sync])

    ProcessLab.wait!(
      fn ->
        with {:ok, bytes} <- File.read(path <> ".status.json"),
             {:ok, %{"status" => "complete"} = status} <- JSON.decode(bytes) do
          status
        else
          _ -> false
        end
      end,
      5_000,
      nil,
      "timing collector terminal drain"
    )
  rescue
    error -> %{status: "incomplete", reason: Exception.message(error)}
  end

  defp soak!(lab, seconds, evidence) do
    File.mkdir_p!(evidence)
    samples = Path.join(evidence, "soak-samples.jsonl")
    policy = Soak.policy()

    result = %{
      requested_seconds: seconds,
      stage: "capture_and_seal",
      performance: %{policy: policy, samples: Path.basename(samples)}
    }

    scenario("soak", result)

    {cfg, child} =
      client!(lab, "paired_exam", "soak", %{"seconds" => seconds, "soak_timings" => true})

    id = cfg["acquisition"]
    started = System.monotonic_time(:millisecond)
    viewer_stop = at(lab, "soak-viewer.stop")
    viewer_metrics = Path.join(evidence, "soak-preview.json")

    viewer = start_soak_viewer!(lab, cfg, seconds, viewer_stop, viewer_metrics)

    IO.puts(
      "Soak started: #{seconds}s of capture. Rates and lag every #{div(Soak.interval_ms(), 1_000)}s."
    )

    {exit_status, failures} =
      File.open!(samples, [:write, :exclusive], fn file ->
        File.chmod!(samples, 0o600)

        try do
          await_soak!(lab, cfg, child, started, file)
        after
          assessment = Soak.observations(samples)

          collector = drain_collector(lab.cfg["checkpoint_timings"])

          timings =
            Soak.timings(lab.cfg["checkpoint_timings"]) ++
              Soak.timings(child.log)

          performance =
            Map.merge(
              result.performance,
              assessment |> Map.put(:sampled_timings, timings) |> Map.put(:collector, collector)
            )

          scenario("soak", Map.put(report().scenarios["soak"], :performance, performance))
        end
      end)

    result = report().scenarios["soak"]
    performance = Map.put(result.performance, :failures, failures)

    result =
      Map.merge(result, %{
        performance: performance,
        client_exit: exit_status,
        client_result: ProcessLab.result(child)
      })

    scenario("soak", result)

    preview =
      finish_soak_preview(viewer, viewer_stop, viewer_metrics, failures != [] or exit_status != 0)

    result = Map.put(result, :preview, preview)
    scenario("soak", result)
    check!(failures == [], "Soak exceeded its performance guardrail")
    check!(exit_status == 0, ProcessLab.failure(child, exit_status))

    if Process.get(:mf_reconnect_at) do
      check!(
        result[:forced_reconnect][:status] == "complete",
        "Controlled reconnect was omitted or never settled"
      )
    end

    progress =
      sql!(lab, """
      SELECT json_build_object(
        'state', a.state, 'authority_state', s.authority_state, 'generation', s.generation,
        'streams', (SELECT json_object_agg(stream, json_build_object(
          'durable_sequence', receipt->>'durable_sequence',
          'durable_sample', receipt->>'durable_sample',
          'terminal', sealed_index->>'terminal',
          'checkpoints', receipt->>'journal_generation'))
        FROM (SELECT DISTINCT ON (stream) stream,receipt,sealed_index FROM stream_attempts
          WHERE acquisition_id=s.id ORDER BY stream,generation DESC) attempts))
      FROM acquisition_sessions s JOIN acquisitions a USING(id) WHERE s.id='#{id}'
      """)
      |> case do
        "" -> nil
        json -> JSON.decode!(json)
      end

    result =
      Map.merge(result, %{
        capture_and_seal_ms: System.monotonic_time(:millisecond) - started,
        progress: progress
      })

    result = verify_soak_reclamation!(lab, cfg, seconds, result)

    measured_bounds!(lab)
    scenario("soak", result)

    check!(
      seconds < 20 or performance.sustained_lag_check_possible,
      "Soak ended without enough observations for the sustained lag check"
    )

    IO.puts("Soak capture sealed. Verifying stored bytes against the fixture.")
    {root, digest, manifest} = manifest!(lab, cfg)
    check!(manifest["defects"] == [], "Soak manifest includes defects")

    result =
      Map.merge(result, %{
        stage: "artifact_verification",
        manifest_digest: digest,
        manifest_bytes: File.stat!(Path.join(root, digest <> ".manifest.mej1")).size
      })

    scenario("soak", result)
    started = System.monotonic_time(:millisecond)
    verified = Oracle.verify!(lab.dir, cfg, root, manifest)

    result =
      Map.merge(result, %{
        stage: "review",
        artifact_verification_ms: System.monotonic_time(:millisecond) - started,
        raw_payload_digests: verified.raw_payload_digests,
        oracle_payload_digests: verified.oracle_payload_digests,
        streams:
          Map.new(verified.coverage, fn {name, coverage} ->
            {name, %{samples: coverage.samples, segments: length(coverage.spans)}}
          end)
      })

    scenario("soak", result)
    started = System.monotonic_time(:millisecond)
    IO.puts("Soak byte verification passed. Checking Exam accepts the synthetic capture.")
    choice = review_choice(manifest, "baseline")
    check!(choice["decision"] == "complete", "Soak must reach complete review")
    action!(lab, id, "review", %{"digest" => digest, "choice" => choice})

    check!(
      count!(lab, "reviews", "acquisition_id='#{id}' AND manifest_digest='#{digest}'") == 1,
      "Soak review did not persist"
    )

    scenario(
      "soak",
      Map.merge(result, %{
        stage: "complete",
        review_ms: System.monotonic_time(:millisecond) - started
      })
    )

    lab
  end

  defp start_soak_viewer!(lab, cfg, seconds, viewer_stop, viewer_metrics) do
    if lab.preview? do
      ready = at(lab, "soak-viewer.ready")

      arguments =
        [
          Path.join(@root, "ops/handheld/monitor_viewer.mjs"),
          at(lab, "server.json"),
          cfg["acquisition"],
          ready,
          viewer_stop,
          viewer_metrics,
          to_string(seconds),
          at(lab, "spool/" <> cfg["acquisition"])
        ] ++
          if Process.get(:mf_reconnect_at),
            do: [at(lab, "qualification/forced-outage.json"), to_string(@reconnect_budget_ms)],
            else: []

      process = launch!(lab, "soak-rtc-viewer", "node", arguments)

      ProcessLab.wait!(
        fn -> File.regular?(ready) end,
        30_000,
        process,
        "soak actual RTP viewer"
      )

      process
    end
  end

  defp verify_soak_reclamation!(lab, cfg, seconds, result) do
    spool_root = at(lab, "spool/" <> cfg["acquisition"])
    spool_result = read(Path.join(spool_root, "result.json"))

    streams =
      Map.new(~w(audio ecg), fn name ->
        records = integer(read(Path.join([spool_root, name, "source.json"]))["sequence"])
        queue = Map.fetch!(spool_result["spool"], name)
        visits = queue["reclamation_visits"]
        # The clean fixture writes audio in batches of at most five, ECG singly.
        minimum = if name == "audio", do: div(records + 4, 5), else: records

        check!(
          records == seconds * if(name == "audio", do: 50, else: 10) and
            is_integer(visits) and visits >= minimum and visits <= records * 2 and
            queue["bytes"] == 0,
          "Spool reclaim work or retained bytes differ for #{name}"
        )

        {name, %{source_records: records, visits: visits, remaining_bytes: queue["bytes"]}}
      end)

    source_records = Enum.sum(Enum.map(Map.values(streams), & &1.source_records))
    visits = Enum.sum(Enum.map(Map.values(streams), & &1.visits))

    Map.put(result, :reclamation, %{
      visits: visits,
      source_records: source_records,
      max_visits: source_records * 2,
      streams: streams
    })
  end

  defp command_recovery!(lab) do
    {lab, _} = paired_case!(lab, @command_suite, %{"seconds" => 20, "preview" => false})
    fault_build(lab, false)
  end

  defp lose_command_result!(lab, cfg, child) do
    id = cfg["acquisition"]

    ProcessLab.wait!(
      fn ->
        count!(
          lab,
          "stream_attempts",
          "acquisition_id='#{id}' AND (receipt->>'durable_sequence')::bigint>0"
        ) == 2
      end,
      15_000,
      child,
      "durable paired admission before command loss"
    )

    arm!(fault_seam(lab, "command_result.all"))
    apply_monitor_gain!(lab, id, child, 15_000)
  end

  defp verify_command_recovery!(lab, cfg, manifest) do
    result = read(reached(fault_seam(lab, "command_result.all")))
    id = result["id"]
    ledger = read(at(lab, "spool/#{cfg["acquisition"]}/monitor.json"))

    check!(
      result["status"] == "applied" and ledger["epoch"] == "1" and ledger["gain"] == "half" and
        map_size(ledger["cache"]) == 1 and ledger["cache"][id]["result"] == result,
      "Lost result did not match the single durable device mutation"
    )

    history =
      for %{"type" => kind, "body" => %{"id" => ^id} = body} <- manifest["facts"],
          kind in ["command_outcome_unknown", "command_applied"],
          do: {kind, body}

    check!(
      history == [{"command_outcome_unknown", %{"id" => id}}, {"command_applied", result}],
      "Frozen manifest must prove unknown outcome followed by exact historical application"
    )

    record(%{unknown_command_outcome_exercised: true})
  end

  defp monitor_faults!(lab) do
    Enum.reduce(["stall", "kill", "startup", "stop"], lab, fn fault, current ->
      {next, _} =
        paired_case!(current, "local-monitor-" <> fault, %{
          "seconds" => if(fault == "stop", do: 30, else: 6),
          "local_monitor_fault" => fault,
          "preview" => fault != "startup"
        })

      next
    end)
  end

  defp paired!(lab) do
    lab = installed_process_fault!(lab)
    lab = monitor_faults!(lab)

    lab = baseline!(lab)
    lab = command_recovery!(lab)

    {lab, _} = paired_case!(lab, "source-gap", %{"seconds" => 3, "gap" => true})
    {lab, _} = paired_case!(lab, "multi-sequence-gap", %{"seconds" => 3, "gap" => 3})
    {lab, _} = paired_case!(lab, "rational-s24", %{"seconds" => 3, "variant" => true})

    lab =
      Enum.reduce(@faults, lab, fn fault, lab ->
        {lab, _} = paired_case!(lab, hd(String.split(fault, ".")), %{"seconds" => 4}, fault)
        lab
      end)

    {lab, _} =
      paired_case!(lab, "spool-capacity", %{
        "seconds" => 25,
        "spool_limits" => %{"audio" => 1_100_000}
      })

    network_denials!(lab)
    lab = source_reset_and_restart!(lab)

    measured_bounds!(lab)
    builds = Path.wildcard(at(lab, "qualification/build-*.json")) |> Enum.map(&read/1)
    check!(builds != [], "Missing separately identified deterministic fault builds")
    record(%{fault_builds: builds})
    fault_build(lab, false)
  end

  defp baseline!(lab) do
    {lab, _} =
      paired_case!(lab, "baseline", %{
        "seconds" => 60,
        "trace_monitor" => true
      })

    lab
  end

  defp source_reset_and_restart!(lab) do
    {lab, reset} = paired_case!(lab, "source-reset", %{"seconds" => 4, "reset" => true})
    check!(reset.coverage["ecg"].samples == 75, "ECG reset cutoff differs")
    paired_restart!(lab, reserved_repeat!(lab, reset.manifest_digest))

    lab
  end

  defp installed_process_fault!(lab) do
    lab = fault_build(lab, false)
    {cfg, child} = client!(lab, "paired_exam", "installed-process-fault", %{"seconds" => 8})
    id = cfg["acquisition"]

    ProcessLab.wait!(
      fn ->
        sql!(
          lab,
          "SELECT count(*) FROM stream_attempts WHERE acquisition_id='#{id}' AND (receipt->>'durable_sequence')::bigint>0"
        ) == "2"
      end,
      30_000,
      child,
      "actual installed durable prefixes"
    )

    outage!(lab, fn -> ProcessLab.kill!(lab.server) end)
    lab = lab |> start_server!() |> login!()
    ProcessLab.await_success!(child, 180_000)
    {root, digest, manifest} = manifest!(lab, cfg)
    result = Oracle.verify!(lab.dir, cfg, root, manifest)

    scenario(
      "installed-process-fault",
      Map.merge(result, %{
        manifest_digest: digest,
        executable_kind: "installed-candidate",
        real_process_kill: true
      })
    )

    lab
  end

  defp measured_bounds!(lab) do
    observations = lab.cfg["checkpoint_timings"] |> File.stream!() |> Enum.map(&JSON.decode!/1)
    bounds = Enum.filter(observations, &(&1["stage"] == "bounds"))
    check!(bounds != [], "Missing actual frame and pending-credit measurements")

    [frame, payload, bytes, frames] =
      for key <- ~w(max_frame_bytes max_payload_bytes max_pending_bytes max_pending_frames) do
        bounds |> Enum.map(&Map.fetch!(&1["measurements"], key)) |> Enum.max()
      end

    spool =
      Path.wildcard(at(lab, "spool/*/result.json"))
      |> Enum.map(fn path ->
        read(path)["spool"]
        |> Map.values()
        |> Enum.reduce(0, fn queue, sum -> sum + queue["maximum"] end)
      end)
      |> Enum.max()

    metadata =
      sql!(
        lab,
        "SELECT coalesce(max((receipt->>'journal_generation')::integer),0) FROM stream_attempts"
      )
      |> integer()

    maxima = %{
      frame_bytes: payload,
      wire_frame_bytes: frame,
      pending_bytes: bytes,
      pending_frames: frames,
      spool_bytes: spool,
      metadata_records: metadata
    }

    bounded =
      Enum.all?(maxima, fn {key, value} -> value >= 0 and value <= Map.fetch!(@limits, key) end)

    record(%{measured_maxima: maxima, bounds_respected: bounded})
    check!(bounded, "Capture exceeded configured limits")
    lab
  end

  defp network_denials!(lab) do
    device = Enum.at(lab.cfg["devices"], 1)
    id = "negative-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    revoke_id = "revoke-" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

    cfg =
      Map.merge(lab.client, %{
        "acquisition" => id,
        "revoke_acquisition" => revoke_id,
        "device" => device["id"],
        "encounter" => device["exam"],
        "wrong_encounter" => lab.client["encounter"],
        "credential_file" => device["credential_file"],
        "negative_result" => at(lab, "spool/#{id}/network-denials.json")
      })

    path = at(lab, "negative.json")
    save(path, cfg)

    child =
      isolate!(
        lab,
        "handheld",
        "mix",
        ["run", Path.join(@root, "apps/handheld/integration/network_denials.exs"), path],
        path
      )

    ProcessLab.await_success!(child, 60_000)
    result = read(cfg["negative_result"])

    check!(
      Enum.sort(result["checked"]) ==
        Enum.sort(
          ~w(wrong_encounter duplicate_json descriptor_mismatch competing_producer stale_generation swapped_number mismatched_epoch nonzero_epoch conflicting_replay)
        ),
      "Network denial coverage incomplete"
    )

    check!(
      count!(lab, "acquisitions", "id='#{id}' AND state='integrity_blocked'") == 1,
      "Conflicting replay did not block the acquisition"
    )

    sql!(lab, "UPDATE device_credentials SET revoked=true WHERE device_id='secondary-gateway'")

    ProcessLab.wait!(
      fn ->
        count!(
          lab,
          "acquisition_manifests m JOIN acquisition_sessions s ON s.id=m.acquisition_id",
          "m.acquisition_id='#{revoke_id}' AND s.authority_state='expired' AND m.body->'defects' @> '[{\"code\":\"interrupted\"}]'::jsonb"
        ) == 1
      end,
      30_000,
      nil,
      "credential revocation"
    )

    scenario("network-denials", result)
  end

  defp restart_records_ready?(root, names) do
    Enum.all?(names, fn name ->
      length(Path.wildcard(Path.join([root, name, "*.batch"]))) >= 3
    end)
  end

  defp reserved_repeat!(lab, manifest_digest) do
    repeat =
      sql!(lab, """
      SELECT a.id
      FROM reviews r JOIN acquisitions a ON a.id=r.repeat_id AND a.parent_acquisition_id=r.acquisition_id
      WHERE r.manifest_digest='#{manifest_digest}' AND a.state='reserved' AND a.profile='paired_exam'
      """)

    check!(Regex.match?(~r/\A[0-9a-f]{64}\z/, repeat), "Expected one reserved repeat acquisition")
    repeat
  end

  defp cold_reconnect!(lab) do
    config = Map.merge(lab.client, %{"boot" => Demo.token(12), "profile" => "paired_exam"})
    spool = at(lab, "spool/#{config["acquisition"]}")
    client_config = at(lab, "cold-client.json")
    save(client_config, config)

    cold_client!(lab, client_config, "describe")
    hello = read(Path.join(spool, "cold-hello.json"))
    save(at(lab, "qualification/cold-hello.json"), hello)

    ProcessLab.stop!(lab.server, "TERM")
    seed_timing = at(lab, "qualification/seed-timings.jsonl")
    save(at(lab, "server.json"), Map.put(lab.cfg, "checkpoint_timings", seed_timing))

    seed =
      isolate!(
        lab,
        "exam",
        "mix",
        [
          "run",
          "--no-start",
          Path.join(@root, "ops/handheld/cold_reconnect_seed.exs"),
          at(lab, "server.json"),
          at(lab, "qualification")
        ],
        nil
      )

    ProcessLab.await_success!(seed, 120_000)
    prefix = read(at(lab, "qualification/cold-prefix.json"))
    save(Path.join(spool, "cold-prefix.json"), prefix)

    # A new server performs ordinary startup reconciliation. Its ingress has
    # never owned the old writer. The OS page cache may contain the history.
    cold_timing = at(lab, "qualification/cold-timings.jsonl")
    lab = put_in(lab.cfg["checkpoint_timings"], cold_timing)
    save(at(lab, "server.json"), lab.cfg)
    lab = start_server!(lab)
    cold_client!(lab, client_config, "open")
    result = read(Path.join(spool, "cold-open.json"))
    verify_cold_projection!(lab, config["acquisition"], result["receipt"])
    collector = drain_collector(cold_timing)

    check!(
      collector["status"] == "complete" and collector["dropped_events"] == 0,
      "Cold reconnect timing evidence was incomplete"
    )

    stages = cold_stages!(cold_timing)

    scenario(
      "cold-reconnect",
      Map.merge(result, %{
        groups: prefix["groups"],
        prefix_predecessor: prefix["receipt"],
        collector: collector,
        server_stages: stages
      })
    )

    lab
  end

  defp cold_client!(lab, config, mode) do
    child =
      isolate!(
        lab,
        "handheld",
        "mix",
        [
          "run",
          Path.join(@root, "ops/handheld/cold_reconnect_client.exs"),
          mode,
          config
        ],
        config
      )

    ProcessLab.await_success!(child, 40_000)
  end

  defp verify_cold_projection!(lab, acquisition, receipt) do
    check!(Regex.match?(~r/\A[a-z0-9-]+\z/, acquisition), "Invalid diagnostic acquisition")

    projected =
      sql!(lab, """
      SELECT receipt::text FROM stream_attempts
      WHERE acquisition_id='#{acquisition}' AND stream='audio' AND generation=2
      """)

    check!(JSON.decode!(projected) == receipt, "Wire receipt differs from durable SQL projection")
  end

  defp cold_stages!(path) do
    wanted = ~w(prefix_confirmation successor_open authorization projection first_durable)

    stages =
      path
      |> File.stream!()
      |> Stream.map(&JSON.decode!/1)
      |> Enum.filter(&(&1["stage"] in wanted and &1["stream"] == "audio"))

    check!(
      Enum.all?(wanted, fn name -> Enum.any?(stages, &(&1["stage"] == name)) end),
      "Missing cold reconnect timing stage"
    )

    stages
  end

  defp paired_restart!(lab, repeat) do
    {cfg, child} =
      client!(lab, "paired_exam", "handheld-restart", %{"seconds" => 12, "acquisition" => repeat})

    root = at(lab, "spool/#{cfg["acquisition"]}")
    names = ~w(audio ecg)

    ProcessLab.wait!(
      fn -> count!(lab, "stream_attempts", "acquisition_id='#{cfg["acquisition"]}'") == 2 end,
      30_000,
      child,
      "restart admission"
    )

    {cutoffs, prepared} =
      outage!(lab, fn ->
        ProcessLab.wait!(
          fn ->
            restart_records_ready?(root, names)
          end,
          30_000,
          child,
          "offline spool"
        )

        {_, status} =
          System.cmd("flock", [
            "--nonblock",
            "--conflict-exit-code",
            "73",
            Path.join(root, "spool.lock"),
            "true"
          ])

        check!(status == 73, "Duplicate spool owner not refused")

        ProcessLab.kill!(child)

        prepared =
          Map.new(~w(identity.json source_started.json), &{&1, File.read!(Path.join(root, &1))})

        {Map.new(names, &{&1, Oracle.restart_cutoff!(Path.join(root, &1))}), prepared}
      end)

    resumed = run_client!(lab, cfg, "paired_exam")
    ProcessLab.await_success!(resumed, 45_000)
    {artifact, digest, manifest} = manifest!(lab, cfg)

    Enum.each(prepared, fn {name, bytes} ->
      check!(File.read!(Path.join(root, name)) == bytes, "Restart changed immutable #{name}")
    end)

    check!(
      Enum.all?(Map.values(manifest["streams"]), &(&1["index"]["terminal"] == "interrupted")),
      "Restart did not interrupt capture"
    )

    result = Oracle.verify!(lab.dir, Map.put(cfg, "restart_cutoffs", cutoffs), artifact, manifest)

    action!(lab, cfg["acquisition"], "review", %{
      "digest" => digest,
      "choice" => %{
        "decision" => "repeat",
        "note" => "Handheld restart interrupted capture",
        "metrics" => []
      }
    })

    append(:review_revisions, digest)

    scenario(
      "handheld-restart",
      Map.merge(result, %{
        manifest_digest: digest,
        synchronized_cutoffs: cutoffs,
        second_owner_refused: true
      })
    )
  end

  defp spot!(lab) do
    lab = fault_build(lab, true)

    {cfg, child} =
      client!(lab, "plx_spot_check", "plx", %{
        "offline_finish" => true,
        "hold_after_ingestion" => true
      })

    root = at(lab, "spool/#{cfg["acquisition"]}")

    ProcessLab.wait!(
      fn -> File.regular?(Path.join(root, "inventory.json")) end,
      30_000,
      child,
      "Durable PLXS inventory"
    )

    inventory = read(Path.join(root, "inventory.json"))
    check!(length(inventory) == 2, "Expected two locally durable PLXS events")

    check!(
      count!(lab, "measurement_events", "acquisition_id='#{cfg["acquisition"]}'") == 0,
      "PLXS fixture reached the server before the offline-ingestion fault"
    )

    outage!(lab, fn -> ProcessLab.kill!(child) end)
    armed = fault_seam(lab, "measurement_commit.all")
    arm!(armed)
    resumed = run_client!(lab, cfg, "plx_spot_check")

    ProcessLab.wait!(
      fn -> File.regular?(reached(armed)) end,
      30_000,
      resumed,
      "Measurement committed before response"
    )

    check!(
      count!(lab, "measurement_events", "acquisition_id='#{cfg["acquisition"]}'") == 1,
      "Qualification seam did not expose exactly one committed event"
    )

    final =
      sql!(
        lab,
        "SELECT final_inventory->>'count',final_inventory->>'digest' FROM acquisition_sessions WHERE id='#{cfg["acquisition"]}'"
      )

    check!(
      final == "2|" <> sha(JSON.encode!(inventory)),
      "Early final inventory differs from the durable local inventory"
    )

    ProcessLab.kill!(lab.server)
    File.rm!(reached(armed))
    lab = lab |> start_server!() |> login!()
    ProcessLab.await_success!(resumed, 120_000)
    {_, digest, manifest} = manifest!(lab, cfg)
    [unusable, usable] = manifest["inventory"]

    check!(
      Enum.map(manifest["inventory"], fn row -> [row["event"]["event_id"], row["fingerprint"]] end) ==
        inventory,
      "PLXS final inventory differs from original local events"
    )

    check!(
      count!(lab, "measurement_events", "acquisition_id='#{cfg["acquisition"]}'") == 2,
      "PLXS replay created missing or duplicate events"
    )

    check!(
      unusable["event"]["metrics"]["spo2"] == ["missing", "nan"],
      "Unusable event unexpectedly eligible"
    )

    event = usable["event"]

    check!(
      %{"name" => "repeat_of", "origin" => "observed", "value" => unusable["event"]["event_id"]} in event[
        "provenance"
      ],
      "Missing PLXS repeat linkage"
    )

    %{
      "clock_id" => "unix_us",
      "boot_id" => "fixture",
      "ticks" => measured_at,
      "uncertainty_ticks" => "0"
    } =
      event["device_time"]

    measured_at = measured_at |> integer() |> DateTime.from_unix!(:microsecond)

    choice = %{
      "decision" => "accept_metrics",
      "metrics" => ["pulse_rate", "spo2"],
      "note" => "Synthetic acceptable completed event",
      "event_id" => event["event_id"]
    }

    id = cfg["acquisition"]

    action!(
      lab,
      id,
      "review",
      %{
        "digest" => digest,
        "choice" => Map.put(choice, "event_id", unusable["event"]["event_id"])
      },
      409
    )

    action!(lab, id, "review", %{"digest" => digest, "choice" => choice})
    action!(lab, id, "review", %{"digest" => digest, "choice" => choice})

    metrics =
      sql!(
        lab,
        "SELECT o.id FROM observations o JOIN reviews r ON r.id=o.decision_id WHERE r.acquisition_id='#{id}' ORDER BY o.id"
      )
      |> String.split("\n", trim: true)

    check!(length(Enum.uniq(metrics)) == 2, "Expected two distinct eligible native observations")
    Enum.each(metrics, &action!(lab, &1, "deliver"))

    ProcessLab.wait!(
      fn ->
        count!(
          lab,
          "outbox_deliveries d JOIN observations o ON o.id=d.observation_id JOIN reviews r ON r.id=o.decision_id",
          "r.acquisition_id='#{id}' AND d.status='confirmed'"
        ) == 2
      end,
      15_000,
      nil,
      "both FHIR deliveries confirmed"
    )

    remote =
      sql!(
        lab,
        "SELECT d.identifier_system,d.identifier_value,d.remote_ref FROM outbox_deliveries d JOIN observations o ON o.id=d.observation_id JOIN reviews r ON r.id=o.decision_id WHERE r.acquisition_id='#{id}' ORDER BY d.id"
      )
      |> String.split("\n", trim: true)

    check!(length(Enum.uniq(remote)) == 2, "Expected two distinct remote deliveries")
    base = hd(lab.cfg["encounters"])["destination"]

    observations =
      for row <- remote do
        [system, external, ref] = String.split(row, "|")
        check!(String.starts_with?(ref, "Observation/"), "Invalid remote observation reference")

        bundle =
          get!(
            base <>
              "/Observation?" <>
              URI.encode_query(%{"identifier" => system <> "|" <> external})
          )
          |> JSON.decode!()

        [resource] =
          for entry <- bundle["entry"] || [],
              get_in(entry, ["search", "mode"]) in [nil, "match"],
              do: entry["resource"]

        check!(
          match?({:ok, _, _}, DateTime.from_iso8601(resource["effectiveDateTime"])) and
            DateTime.compare(
              elem(DateTime.from_iso8601(resource["effectiveDateTime"]), 1),
              measured_at
            ) == :eq,
          "FHIR observation measurement time differs"
        )

        append(:fhir_external_ids, %{external: external, remote: ref})
        ref
      end

    check!(
      length(Enum.uniq(observations)) == 2,
      "Distinct metrics resolved to same remote observation"
    )

    run!(
      lab,
      "hapi-loss-readback",
      "mix",
      ["test", "integration/device_fhir_test.exs", "integration/hapi_integration_test.exs"],
      Path.join(@root, "core/interop"),
      Map.put(lab.env, "FHIR_BASE_URL", base)
    )

    append(:review_revisions, digest)

    scenario("plx", %{
      event_ids: [unusable["event"]["event_id"], event["event_id"]],
      digest: digest,
      local_ingestion_before_ack: true,
      committed_event_replayed: true,
      early_final_inventory: true,
      actual_hapi_loss_readback: true
    })

    lab
  end

  defp browser!(lab) do
    lab = fault_build(lab, false)

    run!(
      lab,
      "browser-capture",
      "mix",
      ["test", "integration/recording_test.exs", "integration/encounter_scope_test.exs"],
      Path.join(@root, "apps/exam"),
      Map.put(lab.env, "DATABASE_URL", lab.cfg["database_url"])
    )

    run!(lab, "browser-microphone", "node", [
      Path.join(@root, "ops/handheld/browser_capture.mjs"),
      at(lab, "server.json")
    ])

    scenario("browser-microphone", %{
      actual_browser_playback: true,
      encounter_scope: true,
      recording: true
    })

    lab
  end
end

MedFabric.HandheldAcceptance.main(System.argv())
