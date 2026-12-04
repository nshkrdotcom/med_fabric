# Run under the exact source or installed Exam dependency context with mix run.
original = System.argv()
System.argv(["--collector-only"])
Code.require_file("run_exam.exs", __DIR__)
System.argv(original)

defmodule MedFabric.Qualification.CollectorCost do
  @moduledoc false
  alias MedFabric.ExamLabTimings, as: Collector

  def run(args) do
    {output, count} = inputs!(args)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    event = [:mf_exam, :qualification, :collector_cost]
    measurements = %{duration_us: 1, start_us: System.monotonic_time(:microsecond)}
    metadata = %{stream: "audio", stage: :checkpoint, operation: :checkpoint, outcome: :ok}
    emit = fn -> for _ <- 1..count, do: :telemetry.execute(event, measurements, metadata) end
    {unattached_us, _} = :timer.tc(emit)
    handle = Collector.start!(output <> ".events.jsonl")
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, event, &Collector.append/4, handle)
    {attached_us, _} = :timer.tc(emit)
    :ok = :telemetry.detach(id)
    {drain_us, :ok} = :timer.tc(fn -> Collector.drain(handle) end)
    status = (output <> ".events.jsonl.status.json") |> File.read!() |> JSON.decode!()

    unless status["status"] == "complete" and status["written_events"] == count and
             status["dropped_events"] == 0 and status["pending_events"] == 0,
           do: raise("Collector cost sample lost events")

    Code.ensure_loaded!(MedFabric.Exam.AcquisitionIngress)
    beam = MedFabric.Exam.AcquisitionIngress |> :code.which() |> to_string()
    lock = Path.expand(Mix.Project.config()[:lockfile] || "mix.lock")
    %{type: :regular} = File.lstat!(lock)
    File.cp!(lock, output <> ".active-mix.lock")

    report = %{
      schema: "medfabric.collector_cost.v1",
      events: count,
      unattached_emit_us: unattached_us,
      attached_emit_us: attached_us,
      drain_us: drain_us,
      overhead_us_per_event: (attached_us - unattached_us) / count,
      classification: "measurement; no hardware-independent timing threshold",
      emitter_io: "callback only reserves bounded atomics and sends measured scalar fields",
      collector: status,
      candidate_beam_sha256: sha(beam),
      lock_sha256: sha(lock),
      collector_source_sha256: sha(Path.join(__DIR__, "run_exam.exs"))
    }

    File.write!(output, [JSON.encode_to_iodata!(report), "\n"], [:exclusive, :sync])
    IO.puts("Collector attached/unattached timing: " <> output)
  end

  defp inputs!(args) do
    {opts, [], []} = OptionParser.parse(args, strict: [output: :string, events: :integer])
    output = opts[:output] || raise("--output NEW_FILE is required")
    count = opts[:events] || 2000
    unless count in 100..4000, do: raise("--events must be 100..4000")

    unless Path.type(output) == :absolute and not File.exists?(output),
      do: raise("Choose a new absolute report path")

    {output, count}
  end

  defp sha(path), do: :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
end

MedFabric.Qualification.CollectorCost.run(System.argv())
