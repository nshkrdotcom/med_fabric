defmodule MedFabric.ExamLabTimings do
  @moduledoc false
  @capacity 4096
  @maximum_events 250_000
  @flush_ms 250
  @roles ~w(audio ecg)

  # The initial incomplete marker is durable before the first capture emitter.
  # A dead VM cannot be expected to report its own loss after the fact.
  def start!(path, opts \\ []) do
    capacity = Keyword.get(opts, :capacity, @capacity)
    unless capacity in 1..@capacity, do: raise("Invalid collector capacity")
    counters = :atomics.new(4, signed: false)

    if File.regular?(path <> ".status.json") do
      suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      File.rename!(path <> ".status.json", path <> ".status." <> suffix <> ".json")
    end

    write_status!(path, "incomplete", counters, capacity)
    parent = self()
    pid = spawn(fn -> collect(path, counters, capacity, parent, opts) end)
    monitor = Process.monitor(pid)

    receive do
      {^pid, :ready} ->
        Process.demonitor(monitor, [:flush])
        %{pid: pid, counters: counters, capacity: capacity}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        raise "Collector failed to open: #{inspect(reason)}"
    after
      5_000 ->
        Process.demonitor(monitor, [:flush])
        raise "Collector opening timed out"
    end
  end

  def append(event, measurements, metadata, handle) do
    if Process.alive?(handle.pid) and reserve(handle.counters, handle.capacity) do
      if :atomics.get(handle.counters, 4) == 0 do
        measured =
          Map.take(
            measurements,
            [
              :duration_us,
              :start_us,
              :max_frame_bytes,
              :max_payload_bytes,
              :max_pending_bytes,
              :max_pending_frames
            ]
          )

        labels =
          Map.take(
            metadata,
            [
              :stream,
              :stage,
              :operation,
              :outcome,
              :cause,
              :operation_id,
              :connection_id,
              :attempt_id
            ]
          )

        send(
          handle.pid,
          {:sample, event, measured, labels, System.monotonic_time(:microsecond),
           System.system_time(:millisecond)}
        )
      else
        :atomics.sub(handle.counters, 1, 1)
        :atomics.add(handle.counters, 2, 1)
      end
    else
      :atomics.add(handle.counters, 2, 1)
    end

    :ok
  end

  def drain(handle, timeout \\ 5_000) do
    :atomics.put(handle.counters, 4, 1)
    monitor = Process.monitor(handle.pid)
    send(handle.pid, {:drain, self(), monitor})

    receive do
      {^monitor, :complete} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {:DOWN, ^monitor, :process, _, reason} ->
        {:error, {:incomplete, reason}}
    after
      timeout ->
        Process.demonitor(monitor, [:flush])
        {:error, :incomplete}
    end
  end

  defp reserve(counters, capacity) do
    count = :atomics.get(counters, 1)

    cond do
      count >= capacity -> false
      :atomics.compare_exchange(counters, 1, count, count + 1) == :ok -> true
      true -> reserve(counters, capacity)
    end
  end

  defp collect(path, counters, capacity, parent, opts) do
    {:ok, file} = :file.open(String.to_charlist(path), [:append, :binary, :raw])
    send(parent, {self(), :ready})
    # Qualification tests can suspend this process to exercise drops and loss;
    # the production emitter never waits on it or serializes JSON.
    loop(%{
      path: path,
      counters: counters,
      capacity: capacity,
      file: file,
      retained: 0,
      flush_ms: Keyword.get(opts, :flush_ms, @flush_ms),
      drain: nil
    })
  end

  defp loop(state) do
    receive do
      {:sample, event, measurements, metadata, mono, wall} ->
        if state.retained < @maximum_events do
          sample = %{
            at_ms: wall,
            monotonic_us: mono,
            start_us: measurements[:start_us],
            stream: role(metadata[:stream]),
            stage: bounded(metadata[:stage] || List.last(event)),
            operation: bounded(metadata[:operation]),
            outcome: bounded(metadata[:outcome]),
            cause: bounded(metadata[:cause]),
            operation_id: opaque(metadata[:operation_id]),
            connection_id: opaque(metadata[:connection_id]),
            attempt_id: opaque(metadata[:attempt_id]),
            duration_us: measurements[:duration_us],
            measurements:
              Map.take(
                measurements,
                [:max_frame_bytes, :max_payload_bytes, :max_pending_bytes, :max_pending_frames]
              )
          }

          :ok = :file.write(state.file, [JSON.encode_to_iodata!(sample), "\n"])
          :atomics.add(state.counters, 3, 1)
        else
          :atomics.add(state.counters, 2, 1)
        end

        :atomics.sub(state.counters, 1, 1)
        loop(%{state | retained: min(@maximum_events, state.retained + 1)})

      {:drain, caller, reference} ->
        :atomics.put(state.counters, 4, 1)
        finish_or_wait(%{state | drain: {caller, reference}})
    after
      state.flush_ms ->
        :ok = :file.sync(state.file)
        write_status!(state.path, "incomplete", state.counters, state.capacity)

        if File.regular?(state.path <> ".drain") do
          :atomics.put(state.counters, 4, 1)
          finish_or_wait(%{state | drain: :file_request})
        else
          finish_or_wait(state)
        end
    end
  end

  defp finish_or_wait(%{drain: nil} = state), do: loop(state)

  defp finish_or_wait(state) do
    if :atomics.get(state.counters, 1) == 0 do
      :ok = :file.sync(state.file)
      :ok = :file.close(state.file)
      write_status!(state.path, "complete", state.counters, state.capacity)

      if is_tuple(state.drain) do
        {caller, reference} = state.drain
        send(caller, {reference, :complete})
      end
    else
      loop(state)
    end
  end

  defp write_status!(path, status, counters, capacity) do
    temporary = path <> ".status.new"

    bytes =
      JSON.encode_to_iodata!(%{
        schema: "medfabric.timings.v1",
        status: status,
        dropped_events: :atomics.get(counters, 2),
        written_events: :atomics.get(counters, 3),
        pending_events: :atomics.get(counters, 1),
        capacity: capacity
      })

    File.write!(temporary, [bytes, "\n"], [:sync])
    File.rename!(temporary, path <> ".status.json")
  end

  defp role(value) when value in @roles, do: value
  defp role(_), do: "other"
  defp bounded(nil), do: nil
  defp bounded(value) when is_atom(value), do: value |> Atom.to_string() |> bounded()
  defp bounded(value) when is_binary(value) and byte_size(value) <= 64, do: value
  defp bounded(_), do: "other"
  defp opaque(nil), do: nil

  defp opaque(value),
    do:
      value
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)
end

if System.argv() != ["--collector-only"] do
  # mix run --no-start --no-halt ../../ops/run_exam.exs --config /absolute/server.json
  {opts, _, []} =
    OptionParser.parse(Enum.reject(System.argv(), &(&1 == "--")), strict: [config: :string])

  c = File.read!(Keyword.fetch!(opts, :config)) |> JSON.decode!()
  entries = Map.new(c["encounters"], &{&1["exam"], &1})

  Application.put_env(:mf_exam, :lab, %{
    deployment_uuid: Map.fetch!(c, "deployment_uuid"),
    device_enabled: true,
    encounters: entries,
    local?: true,
    public_origin: "http://localhost:#{c["http_port"]}",
    turn: %{urls: [], secret: nil, relay?: false},
    proxy_secret: nil,
    database_url: c["database_url"],
    artifact_dir: c["artifact_dir"]
  })

  if directory = c["qualification_fault_build"] do
    Code.require_file("handheld/fault_build.exs", __DIR__)
    MedFabric.Qualification.FaultBuild.install!(directory)
  end

  if c["preview_url"] do
    Application.put_env(:mf_exam, :sidecar, %{
      url: c["preview_url"],
      secret: File.read!(c["preview_credential_file"]) |> String.trim()
    })
  end

  opts = Application.get_env(:mf_exam, MedFabric.ExamWeb.Endpoint, [])

  Application.put_env(
    :mf_exam,
    MedFabric.ExamWeb.Endpoint,
    Keyword.merge(opts,
      server: true,
      url: [host: "localhost", scheme: "http", port: c["http_port"]],
      http: [port: c["http_port"], ip: {127, 0, 0, 1}],
      https: [port: c["tls_port"], ip: {127, 0, 0, 1}, certfile: c["cert"], keyfile: c["key"]],
      check_origin: ["//localhost:#{c["http_port"]}", "//127.0.0.1:#{c["http_port"]}"],
      secret_key_base: c["cookie_secret"]
    )
  )

  if path = c["checkpoint_timings"] do
    {:ok, _} = Application.ensure_all_started(:telemetry)
    collector = MedFabric.ExamLabTimings.start!(path)

    :ok =
      :telemetry.attach_many(
        {__MODULE__, path},
        [
          [:mf_exam, :acquisition_ingress, :checkpoint],
          [:mf_exam, :acquisition_ingress, :writer_checkpoint],
          [:mf_exam, :acquisition_ingress, :frame_scope],
          [:mf_exam, :acquisition_ingress, :commit_return],
          [:mf_exam, :acquisition_ingress, :request_timing],
          [:mf_exam, :acquisition_ingress, :bounds],
          [:mf_exam, :acquisition_ingress, :operation]
        ],
        &MedFabric.ExamLabTimings.append/4,
        collector
      )

    System.at_exit(fn _ ->
      :telemetry.detach({__MODULE__, path})
      MedFabric.ExamLabTimings.drain(collector)
    end)
  end

  {:ok, _} = Application.ensure_all_started(:mf_exam)
  alias MedFabric.Store.DeviceSessions
  db = MedFabric.Exam.context().db

  for d <- c["devices"] do
    true = DeviceSessions.enroll(db, d["id"], File.read!(d["credential_file"]) |> String.trim())

    if c["authorize_scenarios"] do
      for p <- ~w(paired_exam plx_spot_check) do
        e = Map.fetch!(entries, d["exam"])

        {:ok, :ok} =
          DeviceSessions.authorize(
            db,
            e["exam"],
            d["id"],
            p,
            "Synthetic anterior site",
            e["clinician_actor"]
          )
      end
    end
  end

  IO.puts("Synthetic exam ready")
end
