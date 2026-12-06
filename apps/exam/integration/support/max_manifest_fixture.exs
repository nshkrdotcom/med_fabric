# Real native-budget fixture, from apps/exam with the selected runtime/closure:
# mix run --no-start integration/support/max_manifest_fixture.exs -- \
#   --config /private/server.json --out /private/new-evidence --variant high_expansion
# Add --serve to prepare a second native-budget verification, keep a real capture,
# memory probe and authenticated HTTP request for slow_playback_measurement.py.
# Every run needs a fresh private
# database, empty artifact root and empty mode0700 output directory.
defmodule MedFabric.Exam.MaximumManifestFixture do
  alias MedEx.{CanonicalJSON, IntegritySpan, Receipt, Serialization, StreamSpec, StreamWriter}
  alias MedEx.Format.Wav
  alias MedEx.Storage.EffectiveUID
  alias MedEx.Storage.File, as: Storage
  alias MedEx.Wire.FrameV1

  alias MedFabric.Exam.IntegrationFixtures

  alias MedFabric.Exam.{
    AcquisitionFinalizer,
    AcquisitionIngress,
    AcquisitionManifest,
    Context,
    DeviceRootLock
  }

  alias MedFabric.Store.AcquisitionSessions, as: S
  alias MedFabric.Store.{DeviceSessions, Encounters, Postgres}
  @snapshot 16_777_216
  @closure 65_536
  @index 16_777_216
  @manifest 67_108_864

  def run(args) do
    {opts, [], []} =
      OptionParser.parse(Enum.reject(args, &(&1 == "--")),
        strict: [
          config: :string,
          out: :string,
          variant: :string,
          serve: :boolean,
          server_script: :string
        ]
      )

    config = Keyword.fetch!(opts, :config) |> private_json!()
    output = Keyword.fetch!(opts, :out) |> private_empty_dir!()
    variant = Keyword.fetch!(opts, :variant)
    true = variant in ~w(high_expansion compressible escaped)

    [%{"exam" => "encounter", "patient_actor" => "patient", "clinician_actor" => "clinician"}] =
      config["encounters"]

    [] = config["devices"]
    artifact_root = Path.expand(Map.fetch!(config, "artifact_dir"))
    true = artifact_root == Path.join(output, "artifacts")
    File.mkdir!(artifact_root)
    File.chmod!(artifact_root, 0o700)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, check} = Postgres.start_link(url: Map.fetch!(config, "database_url"))

    [[0]] =
      Postgrex.query!(
        check,
        "SELECT count(*) FROM pg_tables WHERE schemaname=current_schema()",
        []
      ).rows

    GenServer.stop(check)
    original_argv = System.argv()
    System.argv(["--config", Keyword.fetch!(opts, :config)])

    server_script =
      Keyword.get(opts, :server_script, Path.expand("../../../../ops/run_exam.exs", __DIR__))

    Code.require_file(server_script)
    System.argv(original_argv)
    context = MedFabric.Exam.context()
    coordinator = Process.whereis(AcquisitionFinalizer)
    :ok = :sys.suspend(coordinator)

    {duration, report} =
      :timer.tc(fn ->
        Task.async(fn -> generate(context, variant, output) end) |> Task.await(:infinity)
      end)

    report =
      Map.merge(report, %{
        generator_us: duration,
        variant: variant,
        source_sha256: Serialization.sha256(File.read!(__ENV__.file)),
        classification: "real SDK and Store native-budget fixture; not a release receipt",
        global_maximum_claim: false,
        maximum_scope:
          "both actual index admission limits and ordinary native evidence budget; plus separate absolute64MiB canonical superset",
        runtime_identity: runtime_identity(),
        measurement_graph:
          "real host; coordinator suspended; explicit real capture and verification workers; private probe process",
        elixir: System.version(),
        otp: to_string(:erlang.system_info(:otp_release))
      })

    write_private!(Path.join(output, "maximum_fixture.json"), JSON.encode!(report))

    if Keyword.get(opts, :serve, false) do
      # Build real physical inputs at the same native admission boundaries. This
      # second acquisition remains pending until the driver requests overlap;
      # no held token, dummy verifier or substituted production function is used.
      pending = Task.async(fn -> prepare(context, variant) end) |> Task.await(:infinity)
      write_private!(Path.join(output, "verification_fixture.json"), JSON.encode!(pending))
      request = request!(config, report)
      write_private!(Path.join(output, "playback_request.json"), JSON.encode!(request))
      {capture, id} = live_capture(context)

      verification = %{
        id: pending.acquisition,
        state: "pending",
        pid: nil,
        ref: nil,
        request_id: nil,
        result: nil
      }

      probe_loop(context, output, capture, id, nil, verification, empty_capture_progress())
    else
      :ok = :sys.resume(coordinator)
      IO.puts(JSON.encode!(report))
    end
  end

  defp generate(c, variant, output) do
    prepared = prepare(c, variant)
    id = prepared.acquisition
    indices = prepared.indices
    {:ok, digest} = IntegrationFixtures.run_finalization(c, id, now() + 300_000)

    {:ok, manifest} =
      AcquisitionManifest.promoted(
        c,
        "encounter",
        id,
        "clinician",
        digest,
        S.manifest_body_limit()
      )

    {:ok, bytes} = AcquisitionManifest.read_manifest(c, id, digest)
    true = CanonicalJSON.encode(manifest) == bytes
    true = byte_size(bytes) in 33_554_432..@manifest

    [[frozen_size, count, pg_text, pg_storage]] =
      S.rows(
        Context.reads(c),
        "SELECT octet_length(f.bytes),a.fact_count,octet_length(m.body::text),pg_column_size(m.body) FROM acquisition_frozen_inputs f JOIN acquisitions a ON a.id=f.acquisition_id JOIN acquisition_manifests m ON m.acquisition_id=a.id WHERE a.id=$1",
        [id]
      )

    true = frozen_size in 1..@snapshot and count in 1..16_384
    manifest_file = Path.join(output, "maximum.manifest.mej1")
    write_private!(manifest_file, bytes)
    [segment | _] = manifest["streams"]["audio"]["index"]["segments"]

    Map.merge(prepared, %{
      schema: "medfabric.maximum-manifest-fixture.v1",
      encounter: "encounter",
      phase: "sealed",
      manifest_path: manifest_file,
      manifest_sha256: digest,
      manifest_bytes: byte_size(bytes),
      snapshot_bytes: frozen_size,
      fact_count: count,
      pg_text_bytes: pg_text,
      pg_column_bytes: pg_storage,
      audio_first_sample: segment["first_sample"],
      audio_segment_sha256: segment["sha256"],
      audio_response_sha256: indices["audio"].response_sha256,
      audio_response_bytes: indices["audio"].response_bytes,
      physical_verified: true,
      qualification: "MEASUREMENT_ONLY; complete all A12 costs and protocol checks"
    })
  end

  defp prepare(c, variant) do
    device = "budget_" <> S.nonce()
    id = "maximum_" <> S.nonce()
    true = DeviceSessions.enroll(c.db, device, S.nonce())

    {:ok, :ok} =
      DeviceSessions.authorize(
        c.db,
        "encounter",
        device,
        "paired_exam",
        "Synthetic resource qualification",
        "clinician"
      )

    specs = Map.new(~w(audio ecg), fn name -> {name, spec(name, id, device, "budget_boot")} end)

    hello = %{
      "api_revision" => 3,
      "acquisition" => id,
      "encounter" => "encounter",
      "boot" => "budget_boot",
      "profile" => "paired_exam",
      "descriptors" => Map.new(specs, fn {name, spec} -> {name, Serialization.to_map(spec)} end)
    }

    {:ok, bind} = S.admit(c.db, %{kind: :device, id: device}, hello)
    keeper = spawn_link(fn -> keep_lease(c, bind) end)

    indices =
      Map.new(Enum.sort(specs), fn {name, spec} ->
        {name, maximum_index(c, bind, name, spec, variant)}
      end)

    {:ok, _} = control(fn -> S.heartbeat(c.db, bind, S.nonce()) end)

    [[used]] =
      S.rows(Context.reads(c), "SELECT evidence_bytes FROM acquisitions WHERE id=$1", [id])

    body_budget = @snapshot - @closure - used - 512
    true = body_budget > 1_048_576
    body = maximum_fact(variant, body_budget)
    one_more = Map.update!(body, "pad", &(&1 <> "x"))

    {:error, :evidence_capacity} =
      control(fn -> S.record_fact(c.db, bind, "resource_qualification", one_more) end)

    {:ok, :ok} = control(fn -> S.record_fact(c.db, bind, "resource_qualification", body) end)

    [[charged]] =
      S.rows(Context.reads(c), "SELECT evidence_bytes FROM acquisitions WHERE id=$1", [id])

    true = charged == @snapshot - @closure
    keeper_ref = Process.monitor(keeper)
    send(keeper, :stop)

    receive do
      {:DOWN, ^keeper_ref, :process, ^keeper, :normal} -> :ok
    after
      5_000 -> raise "lease keeper did not retire"
    end

    {:ok, %{phase: "settlement_pending"}} =
      control(fn -> AcquisitionManifest.finish(c, bind, %{}) end)

    %{
      schema: "medfabric.pending-maximum-verification.v1",
      acquisition: id,
      ordinary_evidence_bytes: charged,
      ordinary_evidence_limit: @snapshot - @closure,
      next_fact_byte_refused: true,
      index_budget: @index,
      indices: indices,
      physical_indices_verified: true,
      phase: "settlement_pending",
      variant: variant
    }
  end

  defp maximum_index(c, bind, name, spec, variant) do
    {:ok, attempt} =
      control(fn ->
        S.scoped(c.db, bind, fn tx, s -> S.reserve_attempt(tx, s, name) end, :update)
      end)

    key = {bind.id, name}
    :ok = DeviceRootLock.gate(c.root_owner, key)

    :ok =
      DeviceRootLock.reserve_attempt(c.root_owner, bind.id, attempt.fence, 536_870_912, 120_000)

    directory = AcquisitionManifest.attempt_dir(c, bind.id, name, attempt.fence)

    opts = [
      owner: self(),
      stream: spec,
      fence: attempt.fence,
      artifact_dir: directory,
      root_owner: c.root_owner,
      limits: S.writer_limits(spec)
    ]

    {:ok, writer} = StreamWriter.start_link(opts ++ effect())
    {:ok, initial} = StreamWriter.receipt(writer, attempt.fence, 1_000)

    {:ok, _} =
      control(fn ->
        S.scoped(
          c.db,
          bind,
          fn tx, _ -> S.record_receipt(tx, attempt.fence, initial) end,
          :update
        )
      end)

    samples = spec.capabilities.max_frame_samples

    for n <- 0..15 do
      {:ok, raw} =
        FrameV1.encode(%FrameV1{
          stream_number: attempt.number,
          source_epoch: 0,
          config_epoch: 0,
          sequence: n,
          first_sample: n * samples,
          sample_count: samples,
          payload: :binary.copy(<<0>>, samples * 2)
        })

      {:ok, wire} = FrameV1.decode(raw)
      {:ok, frame} = FrameV1.bind(wire, attempt.number, spec)
      {:ok, _} = StreamWriter.push(writer, attempt.fence, frame, 1_000)
    end

    commit(c, bind, writer, attempt.fence)
    count = gaps(c, bind, writer, attempt.fence, spec, variant, samples * 16, 1)
    {:ok, closed} = StreamWriter.finish(writer, attempt.fence, effect())

    {:ok, _} =
      control(fn ->
        S.scoped(
          c.db,
          bind,
          fn tx, _ -> S.record_receipt(tx, attempt.fence, closed.receipt, closed) end,
          :update
        )
      end)

    :ok = StreamWriter.retire(writer, attempt.fence, 30_000)

    {:ok, verified} =
      Storage.reconcile_terminal(directory,
        stream: spec,
        fence: attempt.fence,
        root_owner: c.root_owner,
        timeout: 300_000
      )

    index_bytes = byte_size(CanonicalJSON.encode(Serialization.to_map(verified.index)))
    # A sparse or prematurely refused fixture cannot masquerade as maximum.
    true = index_bytes >= div(@index * 99, 100) and index_bytes <= @index
    true = count > 0 and verified.sealed

    expected = %{
      root_owner: c.root_owner,
      index_digest: verified.index_digest,
      descriptor_ref: spec.descriptor_ref,
      fence: attempt.fence,
      journal_id: verified.receipt.journal_id,
      stream_id: name,
      source_epoch: 0
    }

    {:ok, reader} =
      Storage.read_verified_index(directory, verified.index_digest, expected, @index)

    [first | _] = verified.index.segments
    {:ok, raw} = Storage.read_verified_segment(reader, first.first_sample, expected)

    {:ok, header, pad} =
      Wav.header(
        spec.encoding,
        length(spec.channels),
        elem(spec.sample_rate, 0),
        byte_size(raw)
      )

    response = header <> raw <> pad
    :ok = DeviceRootLock.attempt_quiescent(c.root_owner, attempt.fence)
    :ok = DeviceRootLock.release(c.root_owner, key)

    %{
      index_bytes: index_bytes,
      index_sha256: verified.index_digest,
      gap_count: count,
      next_gap_refused: "index_limit",
      receipt: MedEx.Receipt.to_map(verified.receipt),
      response_sha256: Serialization.sha256(response),
      response_bytes: byte_size(response)
    }
  end

  defp gaps(_, _, _, _, _, _, _, n) when n > 40_000,
    do: raise("index maximum was not reached within the bounded legal fixture family")

  defp gaps(c, bind, writer, fence, spec, variant, position, n) do
    if rem(n, 128) == 1, do: {:ok, _} = control(fn -> S.heartbeat(c.db, bind, S.nonce()) end)

    cause =
      if variant == "escaped", do: String.duplicate(<<31>>, 256), else: String.duplicate("x", 256)

    gap = %{
      id: String.pad_trailing("gap_#{n}", 256, "g"),
      first_sequence: 16,
      next_sequence: 16,
      irreversible: true,
      span: %IntegritySpan{
        stream_id: spec.stream_id,
        source_epoch: 0,
        code: :source_gap,
        source: "device",
        first_sample: position + n - 1,
        end_sample: position + n,
        context: %{"cause" => cause}
      }
    }

    :ok = IntegritySpan.validate(gap.span)

    case StreamWriter.record_gap(writer, fence, gap, 1_000) do
      {:ok, _} ->
        commit(c, bind, writer, fence)
        gaps(c, bind, writer, fence, spec, variant, position, n + 1)

      {:error, {:capacity, :index_limit}} ->
        n - 1

      other ->
        raise "maximum index fixture stopped at an unqualified boundary: #{inspect(other)}"
    end
  end

  defp commit(c, bind, writer, fence) do
    {:ok, receipt} = StreamWriter.checkpoint(writer, fence, effect())

    {:ok, _} =
      control(fn ->
        S.scoped(c.db, bind, fn tx, _ -> S.record_receipt(tx, fence, receipt) end, :update)
      end)

    receipt
  end

  defp keep_lease(c, bind) do
    receive do
      :stop -> :ok
    after
      5_000 ->
        case S.heartbeat(c.db, bind, S.nonce()) do
          {:ok, _} -> keep_lease(c, bind)
          {:error, :control_busy} -> keep_lease(c, bind)
          error -> exit({:fixture_lease_failed, error})
        end
    end
  end

  # The fixture's own lease keeper uses the same real per-acquisition permit.
  # Retry only proven pre-checkout contention; no SQL/physical unknown is retried.
  defp control(fun), do: control(fun, now() + 5_000)

  defp control(fun, deadline) do
    case fun.() do
      {:error, :control_busy} = busy ->
        if now() < deadline do
          Process.sleep(5)
          control(fun, deadline)
        else
          busy
        end

      result ->
        result
    end
  end

  defp maximum_fact(variant, target) do
    base = %{"stream" => "audio", "fixture" => variant, "parts" => [], "pad" => ""}

    envelope = fn body ->
      CanonicalJSON.encode(%{"type" => "resource_qualification", "body" => body})
    end

    remaining = target - byte_size(envelope.(base))
    true = remaining > 1_048_576

    body =
      case variant do
        "high_expansion" ->
          # Keep each array within the MEJ1 decoder's cardinality limit.
          # One 10,000-string array costs 30,001 bytes, plus its separator.
          group = List.duplicate("", 10_000)
          groups = div(remaining + 1, 30_002)

          %{
            base
            | "parts" => List.duplicate(group, groups),
              "pad" => String.duplicate("x", remaining - (groups * 30_002 - 1))
          }

        "compressible" ->
          %{base | "pad" => String.duplicate("x", remaining)}

        "escaped" ->
          # Measure the current canonical encoder rather than guessing its escape width.
          unit = byte_size(CanonicalJSON.encode(<<31>>)) - 2

          %{
            base
            | "pad" =>
                String.duplicate(<<31>>, div(remaining, unit)) <>
                  String.duplicate("x", rem(remaining, unit))
          }
      end

    true = byte_size(envelope.(body)) == target
    body
  end

  defp request!(config, report) do
    {:ok, _} = Application.ensure_all_started(:inets)
    [entry] = config["encounters"]
    port = Map.fetch!(config, "http_port")

    uri =
      "http://localhost:#{port}/encounters/encounter?key=" <>
        URI.encode_www_form(entry["clinician_key"])

    {:ok, {{_, 303, _}, headers, _}} =
      :httpc.request(:get, {to_charlist(uri), []}, [autoredirect: false, timeout: 5_000], [])

    cookies =
      for {key, value} <- headers,
          String.downcase(to_string(key)) == "set-cookie",
          do: value |> to_string() |> String.split(";", parts: 2) |> hd()

    true = cookies != []

    %{
      url:
        "http://localhost:#{port}/encounters/encounter/acquisitions/#{report.acquisition}/segment/audio/#{report.audio_first_sample}/#{report.audio_segment_sha256}?revision=#{report.manifest_sha256}",
      headers: %{"Cookie" => Enum.join(cookies, "; ")},
      manifest_sha256: report.manifest_sha256
    }
  end

  defp live_capture(c) do
    parent = self()

    pid =
      spawn(fn ->
        session = "load_" <> S.nonce()
        {:ok, :ok} = Encounters.browser_session(c.db, session, "encounter", "patient", :patient)

        {:ok, creation} =
          S.create_browser(c.db, "encounter", "patient", session, "load_page", S.nonce())

        spec = spec("audio", creation.acquisition, "patient", "load_page", true)

        hello = %{
          "api_revision" => 3,
          "acquisition" => creation.acquisition,
          "encounter" => "encounter",
          "boot" => "load_page",
          "profile" => "browser_microphone",
          "creation" => creation.creation,
          "descriptors" => %{"audio" => Serialization.to_map(spec)}
        }

        {:ok, bind} = S.admit(c.db, %{kind: :browser, id: "patient", session: session}, hello)
        {:ok, ingress, _} = AcquisitionIngress.open(c, bind, "audio", spec.descriptor_ref)
        send(parent, {:capture_started, self(), bind.id})
        capture_loop(c, bind, ingress, 0, empty_capture_progress())
      end)

    receive do
      {:capture_started, ^pid, id} -> {pid, id}
    after
      10_000 -> raise "capture failed to start"
    end
  end

  defp capture_loop(c, bind, ingress, n, progress) do
    progress = capture_notifications(bind.connection, progress)
    if rem(n, 100) == 0, do: {:ok, _} = S.heartbeat(c.db, bind, S.nonce())

    {:ok, bytes} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: 0,
        config_epoch: 0,
        sequence: n,
        first_sample: n * 960,
        sample_count: 960,
        payload: :binary.copy(<<0>>, 1_920)
      })

    {elapsed, result} = :timer.tc(fn -> AcquisitionIngress.call(ingress, {:frame, bytes}) end)

    case result do
      {:ok, response} ->
        progress = receipt_progress(progress, Map.get(response, :receipt))

        progress = %{
          progress
          | frames: n + 1,
            last_frame_us: elapsed,
            maximum_frame_us: max(progress.maximum_frame_us, elapsed)
        }

        Process.put({__MODULE__, :capture_progress}, progress)

        receive do
        after
          20 -> capture_loop(c, bind, ingress, n + 1, progress)
        end

      _ ->
        :ok
    end
  catch
    :exit, _ -> :ok
  end

  defp capture_notifications(connection, progress) do
    receive do
      {:acquisition_durable, ^connection, %Receipt{} = receipt} ->
        capture_notifications(connection, receipt_progress(progress, receipt))

      {:acquisition_failed, ^connection} ->
        exit(:capture_failed)
    after
      0 -> progress
    end
  end

  defp receipt_progress(progress, %Receipt{} = receipt),
    do: %{
      progress
      | durable_sequence: receipt.durable_sequence,
        durable_sample: receipt.durable_sample
    }

  defp receipt_progress(progress, _), do: progress

  defp empty_capture_progress,
    do: %{
      frames: 0,
      durable_sequence: 0,
      durable_sample: 0,
      last_frame_us: 0,
      maximum_frame_us: 0
    }

  defp observed_capture_progress(pid, prior) do
    case Process.info(pid, :dictionary) do
      {:dictionary, entries} ->
        case List.keyfind(entries, {__MODULE__, :capture_progress}, 0) do
          {_, progress} -> progress
          _ -> prior
        end

      nil ->
        prior
    end
  end

  defp probe_loop(c, output, capture, id, control, verification, progress) do
    verification = verification_tick(c, output, verification)
    progress = observed_capture_progress(capture, progress)
    sample = probe_sample(c, capture, control, verification, progress)
    atomic_private!(Path.join(output, "playback_probe.json"), JSON.encode!(sample))
    control = poll_control_request(c, output, id, control)

    receive do
    after
      10 -> probe_loop(c, output, capture, id, control, verification, progress)
    end
  end

  defp probe_sample(c, capture, control, verification, progress) do
    state = :sys.get_state(c.root_owner)
    memory = Map.new(:erlang.memory())

    %{
      schema: "medfabric.playback-probe.v1",
      at_ms: System.system_time(:millisecond),
      beam_os_pid: String.to_integer(System.pid()),
      playback_slots: map_size(state.playbacks),
      verification_jobs: map_size(state.jobs),
      verification_active:
        verification.state == "running" and
          match?(%{owner: owner} when owner == verification.pid, state.jobs[verification.id]),
      verification_acquisition: verification.id,
      verification_state: verification.state,
      verification_request_id: verification.request_id,
      capture_active:
        Process.alive?(capture) and
          Enum.any?(state.resources, fn {_, row} -> row.active end),
      capture_progress: progress,
      memory_quota: state.quotas.memory_bytes,
      beam_process_bytes: memory.processes,
      beam_binary_bytes: memory.binary,
      beam_total_bytes: memory.total,
      beam_process_count: :erlang.system_info(:process_count),
      beam_port_count: :erlang.system_info(:port_count),
      mailbox_messages: total_mailbox_messages(),
      fd_count: open_fd_count(),
      control: control,
      classification: "test host probe; not production telemetry or qualification"
    }
  end

  defp total_mailbox_messages do
    Enum.reduce(Process.list(), 0, fn pid, sum ->
      case Process.info(pid, :message_queue_len) do
        {:message_queue_len, n} -> sum + n
        _ -> sum
      end
    end)
  end

  defp open_fd_count do
    case File.ls("/proc/self/fd") do
      {:ok, names} -> length(names)
      _ -> nil
    end
  end

  defp poll_control_request(c, output, id, control) do
    case File.read(Path.join(output, "playback_control_request.json")) do
      {:ok, bytes} ->
        %{"action" => "urgent_stop", "request_id" => request} = JSON.decode!(bytes)
        true = is_binary(request) and byte_size(request) in 1..96
        File.rm!(Path.join(output, "playback_control_request.json"))
        {elapsed, result} = :timer.tc(fn -> S.stop(c.db, "encounter", id, "clinician") end)
        value = %{request_id: request, elapsed_us: elapsed, ok: match?({:ok, _}, result)}
        atomic_private!(Path.join(output, "playback_control_result.json"), JSON.encode!(value))
        value

      {:error, :enoent} ->
        control

      error ->
        raise "control request unreadable: #{inspect(error)}"
    end
  end

  defp verification_tick(c, output, %{state: "pending"} = verification) do
    case File.read(Path.join(output, "playback_verification_request.json")) do
      {:ok, bytes} ->
        start_verification_worker(c, output, verification, bytes)

      {:error, :enoent} ->
        verification

      error ->
        raise "verification request unreadable: #{inspect(error)}"
    end
  end

  defp verification_tick(_c, output, %{state: "running", pid: pid, ref: ref} = verification) do
    receive do
      {:fixture_verification_result, ^pid, result, elapsed} ->
        Process.demonitor(ref, [:flush])

        digest =
          case result do
            {:ok, digest} -> digest
            _ -> nil
          end

        value = %{
          request_id: verification.request_id,
          acquisition: verification.id,
          elapsed_us: elapsed,
          ok: match?({:ok, _}, result),
          manifest_sha256: digest,
          error: if(is_nil(digest), do: inspect(result), else: nil)
        }

        atomic_private!(
          Path.join(output, "playback_verification_result.json"),
          JSON.encode!(value)
        )

        %{verification | state: "finished", result: value}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        raise "actual verification worker died without its result: #{inspect(reason)}"
    after
      0 -> verification
    end
  end

  defp verification_tick(_, _, verification), do: verification

  defp start_verification_worker(c, output, verification, bytes) do
    %{"action" => "start_verification", "request_id" => request, "acquisition" => acquisition} =
      JSON.decode!(bytes)

    true = acquisition == verification.id and is_binary(request) and byte_size(request) in 1..96
    File.rm!(Path.join(output, "playback_verification_request.json"))
    parent = self()
    deadline = now() + 300_000

    {pid, ref} =
      spawn_monitor(fn ->
        {elapsed, result} =
          :timer.tc(fn ->
            IntegrationFixtures.run_finalization(c, acquisition, deadline)
          end)

        send(parent, {:fixture_verification_result, self(), result, elapsed})
      end)

    %{verification | state: "running", pid: pid, ref: ref, request_id: request}
  end

  defp runtime_identity do
    modules = [
      AcquisitionManifest,
      DeviceRootLock,
      S,
      StreamWriter,
      Storage,
      Postgrex,
      Plug.Conn,
      Bandit.Adapter
    ]

    beams =
      Map.new(modules, fn module ->
        {^module, bytes, path} = :code.get_object_code(module)
        {to_string(module), %{sha256: Serialization.sha256(bytes), path: to_string(path)}}
      end)

    versions =
      Map.new(
        [
          :mf_exam,
          :mf_store,
          :med_core,
          :med_capture,
          :postgrex,
          :plug,
          :bandit,
          :thousand_island
        ],
        fn application ->
          version = Application.spec(application, :vsn)
          {to_string(application), if(is_nil(version), do: nil, else: to_string(version))}
        end
      )

    %{beams: beams, applications: versions, substituted_production_modules: false}
  end

  defp spec(name, id, source, boot, browser? \\ false) do
    spec = %StreamSpec{
      acquisition_id: id,
      source_ref: source,
      boot_id: boot,
      stream_id: name,
      source_epoch: 0,
      descriptor_ref: "",
      modality:
        if(browser?,
          do: "medex:browser_microphone",
          else: if(name == "audio", do: "medex:diagnostic_audio", else: "medex:ecg")
        ),
      encoding: :s16le,
      sample_rate: {if(name == "audio", do: 48_000, else: 250), 1},
      channels: [%{id: name, label: name, unit: :unknown, calibration: :unknown}],
      capabilities: %{
        encodings: [:s16le],
        max_frame_samples: if(name == "audio", do: 960, else: 25),
        max_payload_bytes: if(name == "audio", do: 1920, else: 50),
        replay: if(browser?, do: :none, else: :durable_spool),
        commands: []
      }
    }

    %{spec | descriptor_ref: Serialization.descriptor_ref(spec)}
  end

  defp effect, do: [admit_by: now() + 2_000, wait_until: now() + 30_000]
  defp now, do: System.monotonic_time(:millisecond)

  defp private_json!(path) do
    {:ok, uid} = EffectiveUID.resolve()
    {:ok, %{type: :regular, uid: ^uid, mode: mode, size: size}} = File.lstat(path)
    true = Bitwise.band(mode, 0o077) == 0 and size in 1..65_536
    File.read!(path) |> JSON.decode!()
  end

  defp private_empty_dir!(path) do
    path = Path.expand(path)
    {:ok, uid} = EffectiveUID.resolve()
    {:ok, %{type: :directory, uid: ^uid, mode: mode}} = File.lstat(path)
    true = Bitwise.band(mode, 0o077) == 0
    [] = File.ls!(path)
    path
  end

  defp write_private!(path, bytes) do
    File.write!(path, bytes, [:exclusive])
    File.chmod!(path, 0o600)
  end

  defp atomic_private!(path, bytes) do
    temp = path <> ".tmp"
    File.write!(temp, bytes)
    File.chmod!(temp, 0o600)
    File.rename!(temp, path)
  end
end

MedFabric.Exam.MaximumManifestFixture.run(System.argv())
