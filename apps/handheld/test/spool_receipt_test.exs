defmodule MedFabric.Handheld.SpoolReceiptTest do
  use ExUnit.Case, async: true
  alias MedEx.Receipt
  alias MedEx.Wire.FrameV1
  alias MedFabric.Handheld.{Paired, Spool, Wire}
  alias MedFabric.Handheld.Spool.{Batch, Plan}

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join(System.tmp_dir!(), "mf-spool-" <> suffix)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    {_, spec} =
      Paired.sources(%{
        "device" => "fixture",
        "acquisition" => "acq",
        "boot" => "gateway-boot",
        "seed" => 1
      })["audio"]

    pid = start_supervised!({Spool, root: dir, limit: 1_048_576})
    assert :ok = Spool.register(pid, spec)
    {:ok, spool: pid, spec: spec, root: dir}
  end

  test "record binding preserves wire errors, native bytes and the raw fingerprint", c do
    {:ok, wire} = FrameV1.decode(frame(0, 0))

    for {change, expected} <- [
          {%{stream_number: 2}, :invalid_source_frame},
          {%{source_epoch: 1}, :descriptor_mismatch},
          {%{payload: <<0>>}, :stride_mismatch},
          {%{sample_count: c.spec.capabilities.max_frame_samples + 1}, :invalid_sample_count}
        ] do
      {:ok, raw} = FrameV1.encode(struct!(wire, change))
      assert {:error, ^expected} = Plan.record(raw, c.spec)
    end

    assert {:error, :invalid_source_frame} = Plan.record("MEX1", c.spec)

    for epoch <- [0, :unknown] do
      {:ok, raw} = FrameV1.encode(%{wire | config_epoch: epoch})
      assert {:ok, value} = Plan.record(raw, c.spec)
      assert value.config_epoch == epoch
      assert value.fingerprint == MedEx.Serialization.sha256(raw)
    end
  end

  test "a bound source batch never recomputes descriptor identity", c do
    parent = self()
    raw = frame(0, 0)

    worker =
      spawn(fn ->
        receive do
          :go ->
            for _ <- 1..64, do: assert({:ok, _} = Plan.record(raw, c.spec))
            send(parent, {:batch_done, self()})

            receive do
              :stop -> :ok
            end

          :stop ->
            :ok
        end
      end)

    trace = :trace.session_create(__MODULE__, self(), [])

    try do
      1 = :trace.function(trace, {MedEx.Serialization, :descriptor_ref, 1}, true, [:local])
      1 = :trace.process(trace, worker, true, [:call])
      send(worker, :go)
      assert_receive {:batch_done, ^worker}
      delivered = :trace.delivered(trace, worker)
      assert_receive {:trace_delivered, ^worker, ^delivered}
      refute_received {:trace, ^worker, :call, {MedEx.Serialization, :descriptor_ref, _}}
    after
      :trace.session_destroy(trace)
      send(worker, :stop)
    end
  end

  test "the actual spool batch path hashes no bound descriptor", c do
    trace = :trace.session_create(__MODULE__, self(), [])

    try do
      1 = :trace.function(trace, {MedEx.Serialization, :descriptor_ref, 1}, true, [:local])
      1 = :trace.process(trace, c.spool, true, [:call])
      items = for n <- 0..7, do: {n, frame(n, n), n + 1, n + 1}
      assert :ok = Spool.put_batch_and_advance(c.spool, c.root, "audio", items)
      spool = c.spool
      delivered = :trace.delivered(trace, spool)
      assert_receive {:trace_delivered, ^spool, ^delivered}
      refute_received {:trace, ^spool, :call, {MedEx.Serialization, :descriptor_ref, _}}
    after
      :trace.session_destroy(trace)
    end
  end

  test "activation validates durable truth and coverage before replacing recovery state", c do
    initial = receipt(c.spec, 0, 0, 1)
    reply = reply(initial, 1, "connection-a")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, reply)
    persisted = File.read!(Path.join([c.root, "audio", "ack.json"]))

    for bad <- [nil, [], %{}, Map.put(initial, "accepted_sample", "1"), receipt(c.spec, 9, 9, 2)] do
      assert {:error, _} = Spool.activate(c.spool, "audio", c.spec, %{reply | "receipt" => bad})
      assert File.read!(Path.join([c.root, "audio", "ack.json"])) == persisted
    end

    put(c, 0, 0)
    assert :ok = Spool.ack(c.spool, "audio", reply["binding"], receipt(c.spec, 1, 1, 2))
    assert :absent = Spool.get(c.spool, "audio", {0, 0})
  end

  test "an absent production authority stops before the first sample even with negative monotonic time",
       c do
    hub = :ets.new(:missing_source_authority, [:set, :public])
    on_exit(fn -> if :ets.info(hub) != :undefined, do: :ets.delete(hub) end)

    config = %{
      "device" => "fixture",
      "acquisition" => "acq",
      "boot" => "gateway-boot",
      "seed" => 1,
      "spool" => c.root,
      "seconds" => 1,
      "origin_mono_us" => System.monotonic_time(:microsecond)
    }

    source = Paired.sources(config)["audio"]
    assert :ok = Paired.produce(config, c.spool, nil, hub, "audio", source)

    assert %{
             "sequence" => 0,
             "sample" => 0,
             "done" => true,
             "interruption" => "authority_expired"
           } =
             Spool.watermark(c.spool, "audio")

    assert :absent = Spool.get(c.spool, "audio", {0, 0})
    assert Spool.stats(c.spool).bytes == 0
  end

  test "late committed ACK after local invalidation cannot reclaim or change watermark", c do
    put(c, 0, 0)
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "old")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    assert :ok = Spool.invalidate(c.spool, initial["binding"])

    assert {:error, :stale_binding} =
             Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 1, 1, 2))

    assert {:ok, _} = Spool.get(c.spool, "audio", {0, 0})
    fresh = reply(receipt(c.spec, 1, 1, 2), 1, "fresh")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, fresh)
    assert :absent = Spool.get(c.spool, "audio", {0, 0})
  end

  test "late open reply never activates or deletes retained batches", c do
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "initial-stream")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    put(c, 0, 0)
    ack_path = Path.join([c.root, "audio", "ack.json"])
    before = File.read!(ack_path)
    batch = Spool.get(c.spool, "audio", {0, 0})
    hub = :ets.new(:late_open_authority, [:set])

    binding = %{
      "acquisition" => "acq",
      "profile" => "paired_exam",
      "generation" => "1",
      "connection" => "control"
    }

    now = System.monotonic_time(:millisecond)
    :ets.insert(hub, {:authority, binding, now + 30_000})
    control = %{hub: hub, control_binding: binding}
    late = reply(receipt(c.spec, 1, 1, 2), 1, "late-stream")

    assert {:error, :open_deadline_elapsed} =
             Paired.activate_open(c.spool, "audio", c.spec, late, control, now - 1)

    # A heartbeat renewal cannot extend the original open operation's cutoff.
    :ets.insert(hub, {:authority, binding, now + 60_000})

    assert {:error, :open_deadline_elapsed} =
             Paired.activate_open(c.spool, "audio", c.spec, late, control, now - 1)

    assert File.read!(ack_path) == before
    assert Spool.get(c.spool, "audio", {0, 0}) == batch
    :ets.delete(hub)
  end

  test "sample-only gap and following frame share sequence without sharing storage key", c do
    gap =
      MedEx.CanonicalJSON.encode(%{
        "id" => "loss",
        "irreversible" => true,
        "cause" => "source_loss",
        "first" => "0",
        "end" => "4",
        "first_sequence" => "0",
        "next_sequence" => "0"
      })

    assert :ok =
             Spool.put_batch_and_advance(c.spool, c.root, "audio", [
               {0, gap, 0, 4}
             ])

    assert :ok = Spool.put_batch_and_advance(c.spool, c.root, "audio", [{0, frame(0, 4), 1, 5}])
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "current")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    assert :ok = Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 0, 4, 2))
    assert :absent = Spool.get(c.spool, "audio", {0, 0})
    assert {:ok, _} = Spool.get(c.spool, "audio", {0, 4})
    assert :ok = Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 1, 5, 3))
  end

  test "spool gap IDs leave room for the canonical wire operation prefix", c do
    for size <- [92, 93, 96] do
      gap = %{
        "id" => String.duplicate("a", size),
        "irreversible" => true,
        "cause" => "source_loss",
        "first" => "0",
        "end" => "4",
        "first_sequence" => "0",
        "next_sequence" => "0"
      }

      raw = MedEx.CanonicalJSON.encode(gap)
      result = Plan.record(raw, c.spec)

      if size == 92 do
        assert {:ok, metadata} = result
        assert metadata.id == "gap-" <> gap["id"]
        assert byte_size(metadata.id) == 96
        assert metadata.fingerprint == MedEx.Serialization.sha256(raw)
      else
        assert {:error, :invalid_source_gap} = result
      end
    end
  end

  test "hybrid durable activation never reclaims retained source bytes", c do
    put(c, 0, 0)
    valid = reply(receipt(c.spec, 1, 1, 2), 1, "current")

    for fields <- [
          %{"event_id" => "event"},
          %{"fingerprint" => String.duplicate("a", 64)},
          %{"event_id" => nil}
        ] do
      assert {:error, :invalid_activation} =
               Spool.activate(c.spool, "audio", c.spec, Map.merge(valid, fields))

      assert {:ok, _} = Spool.get(c.spool, "audio", {0, 0})
      refute File.exists?(Path.join([c.root, "audio", "ack.json"]))
    end
  end

  test "foreign identity same-generation conflict rollback and missing handoff preserve bytes",
       c do
    for n <- 0..3, do: put(c, n, n)
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "old")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    committed = receipt(c.spec, 2, 2, 4)
    assert :ok = Spool.ack(c.spool, "audio", initial["binding"], committed)

    for changed <- [
          Map.put(committed, "journal_digest", String.duplicate("f", 64)),
          receipt(c.spec, 1, 1, 5),
          Map.put(receipt(c.spec, 3, 3, 5), "stream_id", "ecg")
        ] do
      assert {:error, _} = Spool.ack(c.spool, "audio", initial["binding"], changed)
      assert {:ok, _} = Spool.get(c.spool, "audio", {2, 2})
    end

    successor =
      committed
      |> Map.put("fence", "new")
      |> Map.put("journal_id", "new-journal")
      |> Map.put("journal_generation", "1")
      |> Map.put("journal_digest", MedEx.Serialization.sha256("new"))

    fresh = reply(successor, 2, "new")
    assert {:error, _} = Spool.activate(c.spool, "audio", c.spec, fresh)

    handoff = %{
      "previous" => committed,
      "successor" => successor,
      "imported" => committed,
      "asserted_by" => "authenticated_host"
    }

    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, Map.put(fresh, "handoff", handoff))

    assert {:error, :stale_binding} =
             Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 3, 3, 5))
  end

  test "missed opens require verified journal ancestry back to the stored ACK", c do
    for n <- 0..2, do: put(c, n, n)
    local = receipt(c.spec, 0, 0, 1)
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, reply(local, 1, "old"))
    persisted = File.read!(Path.join([c.root, "audio", "ack.json"]))
    imported = receipt(c.spec, 2, 2, 3)

    [first_missed, second_missed, current] =
      for id <- ~w(b c d) do
        %{
          imported
          | "fence" => id,
            "journal_id" => "j-" <> id,
            "journal_generation" => "1",
            "journal_digest" => MedEx.Serialization.sha256(id)
        }
      end

    handoff = %{
      "previous" => second_missed,
      "successor" => current,
      "imported" => second_missed,
      "asserted_by" => "authenticated_host"
    }

    fresh = reply(current, 4, "online")

    for invalid <- [
          handoff,
          Map.put(handoff, "ancestors", [first_missed]),
          Map.put(handoff, "ancestors", [
            first_missed,
            %{local | "journal_digest" => String.duplicate("f", 64)}
          ]),
          Map.put(handoff, "ancestors", [%{first_missed | "durable_sample" => "1"}, imported]),
          Map.put(handoff, "ancestors", [%{first_missed | "journal_generation" => "2"}, imported]),
          Map.put(handoff, "imported", first_missed)
          |> Map.put("ancestors", [first_missed, imported])
        ] do
      assert {:error, _} =
               Spool.activate(c.spool, "audio", c.spec, Map.put(fresh, "handoff", invalid))

      assert File.read!(Path.join([c.root, "audio", "ack.json"])) == persisted
      assert {:ok, _} = Spool.get(c.spool, "audio", {0, 0})
    end

    valid = Map.put(handoff, "ancestors", [first_missed, imported])
    message = fresh |> Map.put("handoff", valid) |> Map.put("schema", "medfabric.acquisition.v3")
    assert {:ok, decoded} = Wire.decode(JSON.encode!(message))
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, decoded)
    assert :absent = Spool.get(c.spool, "audio", {1, 1})
    assert {:ok, _} = Spool.get(c.spool, "audio", {2, 2})
  end

  test "restart recovers synchronized tail and an ACK persisted before record deletion", c do
    for n <- 0..4, do: put(c, n, n)
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "old")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)

    stop_supervised!(Spool)

    # Author the synchronized crash fixture only after its prior owner stopped.
    File.write!(
      Path.join([c.root, "audio", "ack.json"]),
      JSON.encode!(%{"binding" => initial["binding"], "receipt" => receipt(c.spec, 3, 3, 2)}),
      [:sync]
    )

    pid = start_supervised!({Spool, root: c.root, limit: 1_048_576})
    assert :ok = Spool.register(pid, c.spec)
    assert %{"sequence" => 5, "sample" => 5} = Spool.watermark(pid, "audio")
    assert :ok = Paired.interrupt_after_restart(%{"spool" => c.root}, pid, "audio", c.spec)
    assert %{"done" => true, "interruption" => "source_reset"} = Spool.watermark(pid, "audio")

    assert {:ok, _} =
             Spool.activate(pid, "audio", c.spec, reply(receipt(c.spec, 3, 3, 2), 1, "new"))

    assert :absent = Spool.get(pid, "audio", {0, 0})
    assert {:ok, _} = Spool.get(pid, "audio", {3, 3})
  end

  test "reclamation counts only covered records as backlog grows", c do
    for n <- 0..499, do: put(c, n, n)
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "current")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    before = Spool.stats(c.spool).reclamation_visits
    assert :ok = Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 15, 15, 2))
    assert Spool.stats(c.spool).reclamation_visits - before == 15
    before = Spool.stats(c.spool).reclamation_visits
    assert :ok = Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 15, 15, 2))
    assert Spool.stats(c.spool).reclamation_visits == before
    assert {:ok, _} = Spool.get(c.spool, "audio", {499, 499})
  end

  test "old namespaces, corrupt records and concurrent flock owner fail closed", c do
    assert {:error, _} = Spool.start_link(root: c.root, limit: 4096)
    put(c, 0, 0)
    stop_supervised!(Spool)
    path = Path.join([c.root, "audio", "0-0.batch"])
    File.write!(path, "broken")
    assert {:error, _} = Spool.start_link(root: c.root, limit: 4096)
    assert File.read!(path) == "broken"
    old = Path.join(c.root, "old")
    File.mkdir_p!(old)
    File.chmod!(old, 0o700)
    File.write!(Path.join(old, "identity.json"), "{}")
    before = File.ls!(old) |> Enum.sort()
    assert {:error, :incompatible_spool} = Spool.start_link(root: old, limit: 4096)
    assert Enum.sort(File.ls!(old)) == before
    assert File.read!(Path.join(old, "identity.json")) == "{}"
  end

  test "a record changed after load cannot become covered or reclaimable", c do
    put(c, 0, 0)
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "active")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    ack_path = Path.join([c.root, "audio", "ack.json"])
    persisted = File.read!(ack_path)
    record = Path.join([c.root, "audio", "0-0.batch"])
    {:ok, decoded} = FrameV1.decode(frame(0, 0))
    {:ok, changed} = FrameV1.encode(%{decoded | payload: <<7, 0>>})
    {:ok, bytes} = Batch.encode([changed])
    File.write!(record, bytes)

    assert {:error, :source_record_changed} =
             Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 1, 1, 2))

    assert File.read!(ack_path) == persisted
    assert File.exists?(record)
  end

  test "an exact record replay still has to name its exact ending cursor", c do
    put(c, 0, 0)

    assert {:error, :invalid_source_batch} =
             Spool.put_batch_and_advance(c.spool, c.root, "audio", [{0, frame(0, 0), 2, 99}])

    assert %{"sequence" => 1, "sample" => 1} = Spool.watermark(c.spool, "audio")
  end

  for stored_ack? <- [true, false] do
    @tag stored_ack?: stored_ack?
    test "authenticated predecessor import with stored ACK #{stored_ack?}", c do
      for q <- 0..2, do: put(c, q, q)
      previous = receipt(c.spec, 0, 0, 1)

      if c.stored_ack?,
        do: assert({:ok, _} = Spool.activate(c.spool, "audio", c.spec, reply(previous, 1, "old")))

      recovered = receipt(c.spec, 2, 2, 3)

      successor =
        recovered
        |> Map.put("fence", "successor")
        |> Map.put("journal_id", "next-journal")
        |> Map.put("journal_generation", "1")
        |> Map.put("journal_digest", MedEx.Serialization.sha256("successor"))

      handoff = %{
        "previous" => recovered,
        "successor" => successor,
        "imported" => recovered,
        "asserted_by" => "authenticated_host"
      }

      assert {:ok, _} =
               Spool.activate(
                 c.spool,
                 "audio",
                 c.spec,
                 Map.put(reply(successor, 2, "fresh"), "handoff", handoff)
               )

      assert :absent = Spool.get(c.spool, "audio", {1, 1})
      assert {:ok, _} = Spool.get(c.spool, "audio", {2, 2})
    end
  end

  test "duplicate metadata keys and symlinked metadata cannot replace recovery state", c do
    file = Path.join(c.root, "duplicate.json")
    File.write!(file, ~s({"sequence":0,"sequence":9}))
    assert_raise ArgumentError, fn -> Spool.read_json(file, nil) end
    linked = Path.join(c.root, "link.json")
    File.ln_s!(file, linked)
    assert_raise ArgumentError, fn -> Spool.read_json(linked, nil) end
  end

  test "supervised shutdown releases the OS lock before immediate restart", c do
    assert {:error, :spool_already_owned} = Spool.start_link(root: c.root)

    for _ <- 1..20 do
      stop_supervised!(Spool)
      spool = start_supervised!({Spool, root: c.root})
      assert :ok = Spool.register(spool, c.spec)
    end
  end

  test "a capacity-limited batch refuses atomically with no successful prefix", c do
    stop_supervised!(Spool)
    size = byte_size(frame(0, 0)) + 44
    spool = start_supervised!({Spool, root: c.root, limit: size})
    assert :ok = Spool.register(spool, c.spec)

    assert {:error, :spool_full} =
             Spool.put_batch_and_advance(spool, c.root, "audio", [
               {0, frame(0, 0), 1, 1},
               {1, frame(1, 1), 2, 2}
             ])

    assert %{"sequence" => 0, "sample" => 0} = Spool.watermark(spool, "audio")
    assert :absent = Spool.get(spool, "audio", {0, 0})
    assert :absent = Spool.get(spool, "audio", {1, 1})
    stop_supervised!(Spool)
    spool = start_supervised!({Spool, root: c.root, limit: size})
    assert :ok = Spool.register(spool, c.spec)
    assert :ok = Paired.interrupt_after_restart(%{}, spool, "audio", c.spec)

    assert %{"sequence" => 0, "sample" => 0, "interruption" => "source_reset"} =
             Spool.watermark(spool, "audio")
  end

  test "recovery refuses surviving batch names beyond a hole and accepts a contiguous prefix",
       c do
    stop_supervised!(Spool)
    # Model the names visible after loss of an unfinished directory barrier.
    install = fn seq ->
      raw = frame(seq, seq)

      File.write!(
        Path.join([c.root, "audio", "#{seq}-#{seq}.batch"]),
        elem(Batch.encode([raw]), 1)
      )
    end

    install.(1)
    spool = start_supervised!({Spool, root: c.root})
    assert {:error, :source_discontinuity} = Spool.register(spool, c.spec)
    stop_supervised!(Spool)

    install.(0)
    spool = start_supervised!({Spool, root: c.root})
    assert :ok = Spool.register(spool, c.spec)
    assert %{"sequence" => 2, "sample" => 2} = Spool.watermark(spool, "audio")
  end

  test "restart removes only uncommitted staging names and never installs their bytes", c do
    put(c, 0, 0)
    stop_supervised!(Spool)
    pending = Path.join([c.root, "audio", "1-1.batch.tmp.AAAAAAAAAAAAAAAA"])
    File.write!(pending, "partial bytes")
    spool = start_supervised!({Spool, root: c.root})
    assert :ok = Spool.register(spool, c.spec)
    assert %{"sequence" => 1, "sample" => 1} = Spool.watermark(spool, "audio")
    refute File.exists?(pending)
    assert {:ok, _} = Spool.get(spool, "audio", {0, 0})
  end

  test "partial ACK retains the immutable batch and restart replays its exact uncovered suffix",
       c do
    items = for q <- 0..4, do: {q, frame(q, q), q + 1, q + 1}
    assert :ok = Spool.put_batch_and_advance(c.spool, c.root, "audio", items)
    path = Path.join([c.root, "audio", "0-0.batch"])
    original = File.read!(path)
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "old")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    assert :ok = Spool.ack(c.spool, "audio", initial["binding"], receipt(c.spec, 2, 2, 2))
    assert File.read!(path) == original

    assert :sys.get_state(c.spool).files
           |> Map.values()
           |> Enum.all?(&(not Map.has_key?(&1, :raw)))

    stop_supervised!(Spool)
    spool = start_supervised!({Spool, root: c.root})
    assert :ok = Spool.register(spool, c.spec)
    assert {:ok, records} = Spool.read_batch(spool, "audio", {2, 2})
    assert Enum.map(records, &elem(&1, 0)) == [{2, 2}, {3, 3}, {4, 4}]
    assert File.read!(path) == original
    fresh = reply(receipt(c.spec, 2, 2, 2), 1, "fresh")
    assert {:ok, _} = Spool.activate(spool, "audio", c.spec, fresh)
    assert :ok = Spool.ack(spool, "audio", fresh["binding"], receipt(c.spec, 5, 5, 3))
    refute File.exists?(path)
  end

  test "wake registration coalesces commits and atomically clears a snapshot", c do
    initial = reply(receipt(c.spec, 0, 0, 1), 1, "current")
    assert {:ok, _} = Spool.activate(c.spool, "audio", c.spec, initial)
    assert {:ok, token, _} = Spool.subscribe(c.spool, "audio", initial["binding"])
    put(c, 0, 0)
    put(c, 1, 1)
    assert_receive {:spool_ready, _, ^token}
    refute_receive {:spool_ready, _, ^token}, 10
    assert {:ok, %{"sequence" => 2}} = Spool.snapshot(c.spool, token)
    put(c, 2, 2)
    assert_receive {:spool_ready, _, ^token}
    assert :ok = Spool.invalidate(c.spool, initial["binding"])
    assert {:error, :stale_subscription} = Spool.snapshot(c.spool, token)
  end

  test "MBQ1 checks count hash record framing and no trailing bytes", c do
    raws = [frame(0, 0), frame(1, 1)]
    assert {:ok, bytes} = Batch.encode(raws)
    assert <<"MBQ1", 2::unsigned-big-32, _::binary>> = bytes
    assert {:ok, records, _} = Batch.decode(bytes)
    assert Enum.map(records, & &1.raw) == raws

    for invalid <- [
          bytes <> <<0>>,
          binary_part(bytes, 0, byte_size(bytes) - 1),
          <<"MBQ1", 0::32, 0::256>>
        ],
        do: assert({:error, _} = Batch.decode(invalid))

    assert {:error, :invalid_source_batch} =
             Spool.put_batch_and_advance(c.spool, c.root, "audio", [
               {0, frame(0, 0), 1, 1},
               {3, frame(3, 3), 4, 4}
             ])

    assert %{"sequence" => 0} = Spool.watermark(c.spool, "audio")
  end

  test "produced watermark survives a full spool without pretending an uninstalled tail is local",
       c do
    put(c, 0, 0)
    assert :ok = Spool.finish_source(c.spool, "audio", 5, 5, "spool_full")
    assert %{"sequence" => 1, "sample" => 1, "done" => true} = Spool.watermark(c.spool, "audio")
    saved = Spool.read_json(Path.join([c.root, "audio", "source.json"]), nil)

    assert saved["sequence"] == 5 and saved["sample"] == 5 and
             saved["interruption"] == "spool_full"
  end

  test "one root lock hosts independent exact stream owners", c do
    root = Path.join(c.root, "independent")
    {:ok, owner} = Spool.start_link(root: root, queue: "root")

    {:ok, audio} =
      Spool.start_link(
        root: root,
        root_owner: owner,
        queue: "audio",
        limit: 62_914_560,
        record_limit: 90_000
      )

    {:ok, ecg} =
      Spool.start_link(
        root: root,
        root_owner: owner,
        queue: "ecg",
        limit: 4_194_304,
        record_limit: 10_000
      )

    try do
      assert {:error, _} = Spool.start_link(root: root, root_owner: owner, queue: "audio")
      assert :ok = Spool.register(audio, c.spec)

      {_, ecg_spec} =
        Paired.sources(%{
          "device" => "fixture",
          "acquisition" => "acq",
          "boot" => "gateway-boot",
          "seed" => 1
        })["ecg"]

      assert :ok = Spool.register(ecg, ecg_spec)
      :ok = :sys.suspend(ecg)

      assert :ok =
               Spool.put_batch_and_advance(audio, root, "audio", [{0, frame(0, 0), 1, 1}], 1000)

      assert %{"sequence" => 1} = Spool.watermark(audio, "audio")
      assert Spool.stats(audio).bytes > 0
    after
      if Process.alive?(ecg), do: :sys.resume(ecg)
      for pid <- [audio, ecg, owner], Process.alive?(pid), do: GenServer.stop(pid)
    end
  end

  defp put(c, q, first),
    do:
      assert(
        :ok =
          Spool.put_batch_and_advance(c.spool, c.root, "audio", [
            {q, frame(q, first), q + 1, first + 1}
          ])
      )

  defp frame(q, first) do
    {:ok, bytes} =
      FrameV1.encode(%FrameV1{
        stream_number: 1,
        source_epoch: 0,
        config_epoch: 0,
        sequence: q,
        first_sample: first,
        sample_count: 1,
        payload: <<4, 0>>
      })

    bytes
  end

  defp receipt(spec, q, sample, gen) do
    %{
      "stream_id" => "audio",
      "source_epoch" => "0",
      "descriptor_ref" => spec.descriptor_ref,
      "fence" => "fence",
      "journal_id" => "journal",
      "journal_generation" => to_string(gen),
      "journal_digest" => MedEx.Serialization.sha256(to_string(gen)),
      "durable_sequence" => to_string(q),
      "durable_sample" => to_string(sample)
    }
  end

  defp reply(receipt, gen, connection) do
    assert {:ok, _} = Receipt.parse(receipt)

    %{
      "type" => "durable",
      "receipt" => receipt,
      "binding" => %{
        "acquisition" => "acq",
        "profile" => "paired_exam",
        "generation" => to_string(gen),
        "connection" => connection,
        "stream" => "audio",
        "fence" => receipt["fence"],
        "journal_id" => receipt["journal_id"]
      }
    }
  end
end
