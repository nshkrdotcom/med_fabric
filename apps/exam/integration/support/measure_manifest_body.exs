# Run in apps/exam with the qualified pinned runtime and a private PostgreSQL 18:
# DATABASE_URL=... mix run --no-start integration/support/measure_manifest_body.exs -- --stress
# DATABASE_URL=... mix run --no-start integration/support/measure_manifest_body.exs -- --manifest /private/evidence/FILE.manifest.mej1
# stdout contains measurements only; this is not an A12 or release PASS receipt.
defmodule MedFabric.Exam.ManifestBodyMeasurement do
  alias MedEx.CanonicalJSON
  alias MedFabric.Store.Postgres
  @file_limit 67_108_864
  @candidate_limit 134_217_728

  def run(args) do
    {kind, bytes} = input(Enum.reject(args, &(&1 == "--")))
    {:ok, value} = CanonicalJSON.decode(bytes, CanonicalJSON.limits(67_108_864, 32_000_000))
    true = byte_size(bytes) <= @file_limit
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, db} = Postgres.start_link(url: System.fetch_env!("DATABASE_URL"), pool_size: 1)

    try do
      [[version, server_encoding, client_encoding, backend, data_directory]] =
        Postgrex.query!(
          db,
          "SELECT current_setting('server_version_num')::integer,current_setting('server_encoding'),current_setting('client_encoding'),pg_backend_pid(),current_setting('data_directory')",
          []
        ).rows

      true = version >= 180_000 and version < 190_000
      true = server_encoding == "UTF8" and client_encoding == "UTF8"
      # Canonical strings admit NUL, but PostgreSQL JSONB must reject it. Keep
      # this outside the accepted-value bound rather than silently omitting it.
      {:error, %Postgrex.Error{postgres: nul_error}} =
        Postgrex.query(db, "SELECT $1::jsonb", [%{"nul" => <<0>>}])

      Postgrex.query!(db, "CREATE TEMP TABLE qc_manifest_body (body jsonb NOT NULL)", [])
      Postgrex.query!(db, "INSERT INTO qc_manifest_body VALUES($1)", [value], timeout: 120_000)

      [[text_bytes, stored_bytes, binary_payload]] =
        Postgrex.query!(
          db,
          "SELECT octet_length(body::text),pg_column_size(body),octet_length(jsonb_send(body)) FROM qc_manifest_body",
          [],
          timeout: 120_000
        ).rows

      true = text_bytes <= @candidate_limit
      # These are the same size predicates as the gated candidate authorized query.
      [] =
        Postgrex.query!(
          db,
          "SELECT body FROM qc_manifest_body WHERE octet_length(body::text)<=$1",
          [text_bytes - 1],
          timeout: 120_000
        ).rows

      parent = self()
      backend = local_backend(backend, data_directory)

      before = %{
        beam_vm_process_bytes: :erlang.memory(:processes),
        beam_binary_bytes: :erlang.memory(:binary),
        postgres_rss_bytes: proc_memory(backend, "VmRSS")
      }

      sampler = spawn(fn -> sample(parent, Process.monitor(parent), backend, empty()) end)

      {elapsed, rows} =
        :timer.tc(fn ->
          Postgrex.query!(
            db,
            "SELECT body FROM qc_manifest_body WHERE octet_length(body::text)<=$1",
            [text_bytes],
            timeout: 120_000
          ).rows
        end)

      [[returned]] = rows
      true = CanonicalJSON.encode(returned) == bytes
      send(sampler, :stop)

      samples =
        receive do
          {:samples, ^sampler, result} -> result
        after
          5_000 -> raise "sampler missing"
        end

      report = %{
        schema: "medfabric.manifest-body-measurement.v1",
        fixture: kind,
        canonical_sha256: MedEx.Serialization.sha256(bytes),
        canonical_bytes: byte_size(bytes),
        postgres_version: version,
        server_encoding: server_encoding,
        client_encoding: client_encoding,
        pg_text_bytes: text_bytes,
        pg_column_bytes: stored_bytes,
        jsonb_wire_value_bytes: binary_payload,
        single_column_data_row_bytes: binary_payload + 11,
        data_row_overhead_scope:
          "one DataRow only; excludes descriptions, completion, TLS and transport",
        exact_cap_us: elapsed,
        measured_samples: samples,
        candidate_body_cap: @candidate_limit,
        before_query_samples: before,
        nul_rejected: true,
        nul_sqlstate: to_string(Map.fetch!(nul_error, :pg_code)),
        backend_memory_namespace_verified: not is_nil(backend),
        production_timeout_tested: false,
        concurrent_capture_tested: false,
        qualification: "MEASUREMENT_ONLY; A12 remains open until full host criteria are checked"
      }

      IO.puts(JSON.encode!(report))
    after
      GenServer.stop(db)
    end
  end

  defp input(["--manifest", path]) do
    bytes = File.read!(path)

    {:ok, %{"schema" => "medfabric.acquisition-manifest.v4"}} =
      CanonicalJSON.decode(bytes, CanonicalJSON.limits(67_108_864, 32_000_000))

    {"supplied_v3_manifest; physical authority must be verified by the release harness", bytes}
  end

  defp input(["--stress"]) do
    # Canonical grammar superset, intentionally not a clinical evidence fixture.
    # Exercise escaping, UTF-8, booleans/null, nested arrays and high compression.
    controls = Enum.map_join(1..31, fn point -> <<point::utf8>> end)

    unicode =
      Enum.map_join(
        [0x7F, 0x7FF, 0x800, 0xD7FF, 0xE000, 0xFFFF, 0x10000, 0x10FFFF],
        fn point -> <<point::utf8>> end
      )

    corpus = controls <> unicode <> "\\\"é"
    rows = for _ <- 1..16_384, do: %{"a" => ["", true, nil, false, corpus], "b" => ""}
    value = %{"schema" => "medfabric.canonical-budget-stress.v1", "rows" => rows, "pad" => ""}
    padding = @file_limit - byte_size(CanonicalJSON.encode(value))
    bytes = CanonicalJSON.encode(%{value | "pad" => String.duplicate("x", padding)})
    true = byte_size(bytes) == @file_limit
    {"maximum_file_canonical_grammar_superset; not clinical evidence", bytes}
  end

  defp input(_), do: raise("use --stress or --manifest FILE")

  defp empty,
    do: %{
      samples: 0,
      beam_process_bytes: 0,
      beam_vm_process_bytes: 0,
      beam_binary_bytes: 0,
      postgres_rss_bytes: nil,
      postgres_hwm_bytes: nil,
      interval_ms: 1,
      peak_scope:
        "observed query+canonical parity; VM process heap includes Postgrex decoding; VmHWM is backend lifetime"
    }

  defp sample(parent, ref, backend, peak) do
    process_memory =
      case Process.info(parent, :memory) do
        {:memory, bytes} -> bytes
        _ -> 0
      end

    next = %{
      peak
      | samples: peak.samples + 1,
        beam_process_bytes: max(peak.beam_process_bytes, process_memory),
        beam_vm_process_bytes: max(peak.beam_vm_process_bytes, :erlang.memory(:processes)),
        beam_binary_bytes: max(peak.beam_binary_bytes, :erlang.memory(:binary)),
        postgres_rss_bytes: larger(peak.postgres_rss_bytes, proc_memory(backend, "VmRSS")),
        postgres_hwm_bytes: larger(peak.postgres_hwm_bytes, proc_memory(backend, "VmHWM"))
    }

    receive do
      :stop -> send(parent, {:samples, self(), next})
      {:DOWN, ^ref, :process, ^parent, _} -> :ok
    after
      1 -> sample(parent, ref, backend, next)
    end
  end

  defp larger(nil, value), do: value
  defp larger(value, nil), do: value
  defp larger(a, b), do: max(a, b)
  # A remote/other-namespace backend PID may collide with a local process.
  # Do not label that process PostgreSQL or manufacture a zero measurement.
  defp local_backend(pid, data_directory) do
    with {:ok, comm} <- File.read("/proc/#{pid}/comm"),
         true <- String.trim(comm) == "postgres",
         {:ok, cwd} <- File.read_link("/proc/#{pid}/cwd"),
         true <- Path.expand(cwd) == Path.expand(data_directory),
         do: pid,
         else: (_ -> nil)
  end

  defp proc_memory(nil, _), do: nil

  defp proc_memory(pid, label) do
    with {:ok, status} <- File.read("/proc/#{pid}/status"),
         [_, kb] <- Regex.run(Regex.compile!("^" <> label <> ":\\s+([0-9]+) kB$", "m"), status),
         do: String.to_integer(kb) * 1024,
         else: (_ -> nil)
  end
end

MedFabric.Exam.ManifestBodyMeasurement.run(System.argv())
