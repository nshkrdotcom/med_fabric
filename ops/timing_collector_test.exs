System.argv(["--collector-only"])
Code.require_file("run_exam.exs", __DIR__)
ExUnit.start()

defmodule MedFabric.TimingCollectorTest do
  use ExUnit.Case, async: true
  alias MedFabric.ExamLabTimings

  @tag :tmp_dir
  test "emitter drops beyond a bounded queue and terminal drain is explicit", %{tmp_dir: dir} do
    path = Path.join(dir, "events.jsonl")
    collector = ExamLabTimings.start!(path, capacity: 2, flush_ms: 10)
    assert JSON.decode!(File.read!(path <> ".status.json"))["status"] == "incomplete"
    true = :erlang.suspend_process(collector.pid)

    for _ <- 1..10 do
      :ok =
        ExamLabTimings.append(
          [:mf_exam, :checkpoint],
          %{duration_us: 7},
          %{stream: "audio", connection_id: "sensitive"},
          collector
        )
    end

    assert :atomics.get(collector.counters, 1) == 2
    assert :atomics.get(collector.counters, 2) == 8
    true = :erlang.resume_process(collector.pid)
    assert :ok = ExamLabTimings.drain(collector)
    status = JSON.decode!(File.read!(path <> ".status.json"))
    assert status["status"] == "complete"
    assert status["dropped_events"] == 8
    assert status["written_events"] == 2
    refute String.contains?(File.read!(path), "sensitive")
  end

  @tag :tmp_dir
  test "collector death with pending events retains durable incomplete marker", %{tmp_dir: dir} do
    path = Path.join(dir, "events.jsonl")
    collector = ExamLabTimings.start!(path, capacity: 2)
    true = :erlang.suspend_process(collector.pid)

    :ok =
      ExamLabTimings.append(
        [:mf_exam, :checkpoint],
        %{duration_us: 3},
        %{stream: "ecg"},
        collector
      )

    monitor = Process.monitor(collector.pid)
    Process.exit(collector.pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, _, :killed}
    assert {:error, {:incomplete, :noproc}} = ExamLabTimings.drain(collector)
    assert JSON.decode!(File.read!(path <> ".status.json"))["status"] == "incomplete"
  end
end
