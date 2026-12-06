defmodule MedFabric.Acceptance.Oracle do
  @moduledoc false
  # Independent fixture math: deliberately does not load MedEx, application
  # modules, stream decoders, clock fitters, or production sample generators.
  def sha(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  def read(path), do: path |> File.read!() |> JSON.decode!()
  def check!(true, _message), do: :ok
  def check!(_other, message), do: raise(message)

  def verify!(directory, cfg, root, manifest) do
    check!(
      manifest["schema"] == "medfabric.acquisition-manifest.v4",
      "Unsupported acquisition manifest revision"
    )

    if cfg["local_monitor_fault"] == "stop" do
      check!(
        manifest["disposition"] == "interrupted" and
          Enum.any?(manifest["facts"], &(&1["type"] == "operator_stop")),
        "Missing operator stop in the interrupted recording"
      )
    end

    checks =
      for {name, stream} <- manifest["streams"], into: %{} do
        {name, stream!(directory, cfg, root, name, stream)}
      end

    check!(Map.keys(checks) |> Enum.sort() == ["audio", "ecg"], "Missing waveform stream")

    %{
      raw_payload_digests: Map.new(checks, fn {name, value} -> {name, value.raw} end),
      oracle_payload_digests: Map.new(checks, fn {name, value} -> {name, value.expected} end),
      coverage: Map.new(checks, fn {name, value} -> {name, value.coverage} end),
      clock_holdouts: Map.new(checks, fn {name, value} -> {name, value.clock} end),
      duplicate_logical_frames: 0
    }
  end

  defp stream!(directory, cfg, root, name, stream) do
    index = stream["index"]
    check!(index["schema_version"] == "4", "Unsupported StreamIndex revision")
    desc = index["stream"]
    width = Map.fetch!(%{"s16le" => 2, "s24le" => 3, "s32le" => 4}, desc["encoding"])
    channels = length(desc["channels"])
    source = if name == "audio", do: 1, else: 2

    {spans, raw} =
      read_segments!(index["segments"], Path.join(root, name), channels * width)

    gaps =
      for span <- index["spans"],
          span["code"] == "source_gap",
          do: {integer(span["first_sample"]), integer(span["end_sample"])}

    expected_gaps = expected_gaps(name, cfg["gap"], index)
    check!(gaps == expected_gaps, "Unexpected source gaps for #{name}")

    edge =
      Enum.reduce(Enum.sort(spans ++ gaps), 0, fn {first, last}, edge ->
        check!(first == edge and last > first, "Duplicate, overlap, or undeclared gap in #{name}")
        last
      end)

    [num, den] = Enum.map(desc["sample_rate"], &integer/1)

    check_sample_count!(directory, cfg, name, index, edge, num, den)
    raw = hash_hex(raw)

    expected =
      0..(edge - 1)//65_536
      |> Enum.reduce(:crypto.hash_init(:sha256), fn first, hash ->
        pcm =
          samples(
            first,
            min(first + 65_536, edge),
            channels,
            width,
            cfg["seed"],
            source,
            expected_gaps,
            1
          )

        :crypto.hash_update(hash, pcm)
      end)
      |> hash_hex()

    check!(raw == expected, "Independent raw sample hash differs for #{name}")
    clock = clock!(directory, cfg, stream, name, edge, num, den)
    check!(clock.violations == 0, "Clock holdout outside interval for #{name}")

    %{
      raw: raw,
      expected: expected,
      coverage: %{
        spans: Enum.map(spans, &Tuple.to_list/1),
        gaps: Enum.map(gaps, &Tuple.to_list/1),
        samples: edge,
        index_digest: stream["digest"]
      },
      clock: clock
    }
  end

  defp read_segments!(segments, root, bytes_per_sample) do
    Enum.map_reduce(segments, :crypto.hash_init(:sha256), fn seg, hash ->
      first = integer(seg["first_sample"])
      last = integer(seg["end_sample"])
      fence = seg["fence"]
      chunk = integer(seg["chunk"])
      offset = integer(seg["payload_offset"])
      size = integer(seg["byte_size"])
      record = integer(seg["record_offset"])

      check!(
        is_binary(fence) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, fence),
        "Invalid segment fence"
      )

      verify_chunk_range!(chunk, record, offset, size, (last - first) * bytes_per_sample)

      path = Path.join([root, fence, String.pad_leading(to_string(chunk), 8, "0") <> ".mec4"])

      for directory <- [root, Path.join(root, fence)] do
        check!(File.lstat!(directory).type == :directory, "Chunk directory must not be a link")
      end

      check!(File.lstat!(path).type == :regular, "Chunk must be a regular file")
      {:ok, file} = :file.open(String.to_charlist(path), [:read, :binary, :raw])

      bytes =
        try do
          {:ok, bytes} = :file.pread(file, offset, size)
          bytes
        after
          :ok = :file.close(file)
        end

      check!(
        sha(bytes) == seg["sha256"] and byte_size(bytes) == size,
        "Chunk payload integrity or sample length differs"
      )

      {{first, last}, :crypto.hash_update(hash, bytes)}
    end)
  end

  defp verify_chunk_range!(chunk, record, offset, size, expected_bytes) do
    check!(
      chunk in 1..99_999_999 and record >= 0 and offset >= record + 84 and
        size > 0 and size <= 262_144 and size == expected_bytes,
      "Invalid bounded chunk range"
    )
  end

  defp expected_gaps(name, gap, index) do
    case {name, gap} do
      {"audio", true} ->
        [{1920, 2020}]

      {"audio", 3} ->
        assert_gap_sequences!(index)
        [{1920, 2220}]

      _ ->
        []
    end
  end

  defp check_sample_count!(
         directory,
         %{"local_monitor_fault" => "stop"} = cfg,
         name,
         index,
         edge,
         num,
         den
       ) do
    spool = Path.join([directory, "spool", cfg["acquisition"], name])
    source = read(Path.join(spool, "source.json"))
    acknowledged = read(Path.join(spool, "ack.json"))["receipt"]["durable_sample"] |> integer()
    produced = source["sample"]

    check!(
      index["terminal"] == "interrupted" and source["done"] == true and
        acknowledged > 0 and acknowledged <= edge and edge <= produced and
        produced < div(cfg["seconds"] * num, den) and retained_cutoff!(spool) == produced,
      "Operator stop lost acknowledged or retained #{name} samples"
    )
  end

  defp check_sample_count!(_directory, cfg, name, _index, edge, num, den) do
    cond do
      cfg["restart_cutoffs"] ->
        check!(edge == cfg["restart_cutoffs"][name], "Restart cutoff differs")

      is_map(cfg["spool_limits"]) || cfg["reset"] ->
        :ok

      true ->
        check!(edge == div(cfg["seconds"] * num, den), "Wrong sample count for #{name}")
    end
  end

  defp hash_hex(hash), do: hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

  defp assert_gap_sequences!(index) do
    check!(
      Enum.map(index["gaps"], &{&1["first_sequence"], &1["next_sequence"]}) == [{"2", "5"}],
      "Multi-record gap sequence coverage differs"
    )
  end

  def samples(first, last, channels, width, seed, source, gaps, divisor) do
    for i <- first..(last - 1)//1,
        i < last,
        not Enum.any?(gaps, fn {a, b} -> i >= a and i < b end),
        ch <- 1..channels,
        into: <<>> do
      value = div(rem(i * 37 + seed * 17 + ch * 13 + source * 101, 65_536) - 32_768, divisor)
      <<value::little-signed-size(width * 8)>>
    end
  end

  def monitor!(directory, cfg, manifest) do
    root = Path.join([directory, "spool", cfg["acquisition"]])
    monitor = read(Path.join(root, "monitor.json"))
    [mutation] = Map.values(monitor["cache"])

    check!(
      monitor["epoch"] == "1" and monitor["gain"] == "half" and
        Enum.any?(manifest["facts"], fn fact ->
          fact["type"] == "command_applied" and fact["body"] == mutation["result"]
        end),
      "Committed monitor command differs from the exact persisted result"
    )

    changed = integer(mutation["result"]["application"]["first_sample"])

    {edge, count, before, after_change, raw, expected} =
      File.stream!(Path.join(root, "monitor-truth.jsonl"))
      |> Enum.reduce(
        {0, 0, 0, 0, :crypto.hash_init(:sha256), :crypto.hash_init(:sha256)},
        &monitor_record!(&1, &2, cfg, changed)
      )

    check!(
      before > 0 and after_change > 0 and edge > changed,
      "Monitor trace must independently exercise both committed gain states"
    )

    %{
      command_mutations: 1,
      monitor_checked_samples: count,
      monitor_skipped_samples: cfg["seconds"] * 48_000 - count,
      monitor_trace_digest: Base.encode16(:crypto.hash_final(raw), case: :lower),
      monitor_oracle_trace_digest: Base.encode16(:crypto.hash_final(expected), case: :lower)
    }
  end

  defp monitor_record!(line, {edge, checked, before, after_change, raw, expected}, cfg, changed) do
    record = JSON.decode!(line)
    first = record["first"]
    count = record["count"]
    last = first + count

    check!(
      first >= edge and count > 0 and last <= cfg["seconds"] * 48_000,
      "Monitor trace overlaps, duplicates or exceeds the source"
    )

    check!(
      last <= changed or first >= changed,
      "Monitor trace crosses a committed gain boundary"
    )

    divisor = if first >= changed, do: 2, else: 1
    pcm = samples(first, last, 1, 2, cfg["seed"], 1, [], divisor)
    expected_digest = sha(pcm)
    check!(record["sha256"] == expected_digest, "Monitor sample digest differs")
    before = before + if(divisor == 1, do: count, else: 0)
    after_change = after_change + if(divisor == 2, do: count, else: 0)

    {last, checked + count, before, after_change,
     :crypto.hash_update(raw, Base.decode16!(record["sha256"], case: :mixed)),
     :crypto.hash_update(expected, Base.decode16!(expected_digest, case: :mixed))}
  end

  # Exact rational interval evaluation, not the production clock estimator.
  defp fraction([n, d]), do: ratio(integer(n), integer(d))
  defp fraction(v), do: {integer(v), 1}

  defp ratio(n, d) when d > 0 do
    g = Integer.gcd(abs(n), d)
    {div(n, g), div(d, g)}
  end

  defp add({a, b}, {c, d}), do: ratio(a * d + c * b, b * d)
  defp sub(a, {c, d}), do: add(a, {-c, d})
  defp mul({a, b}, {c, d}), do: ratio(a * c, b * d)
  defp le?({a, b}, {c, d}), do: a * d <= c * b
  defp low(values), do: Enum.reduce(values, fn a, b -> if le?(a, b), do: a, else: b end)
  defp high(values), do: Enum.reduce(values, fn a, b -> if le?(a, b), do: b, else: a end)
  defp floor_r({n, d}), do: Integer.floor_div(n, d)
  defp ceil_r({n, d}), do: -Integer.floor_div(-n, d)
  defp trunc_r({n, d}), do: div(n, d)
  def integer(v) when is_integer(v), do: v
  def integer(v) when is_binary(v), do: String.to_integer(v)

  defp clock!(directory, cfg, stream, name, edge, num, den) do
    clock = stream["clock"]

    if clock["state"] != "bounded" or edge == 0 do
      %{state: "unavailable", tested: 0, violations: 0}
    else
      spool = Path.join([directory, "spool", cfg["acquisition"]])
      identity_bytes = File.read!(Path.join(spool, "identity.json"))
      identity = JSON.decode!(identity_bytes)
      witness = read(Path.join(spool, "source_started.json"))
      origin = witness["origin_us"]

      check!(
        map_size(witness) == 3 and witness["boot"] == identity["boot"] and
          witness["identity_digest"] == sha(identity_bytes) and is_binary(origin) and
          Regex.match?(~r/\A[1-9][0-9]{0,19}\z/, origin) and
          integer(origin) <= 0xFFFFFFFFFFFFFFFF,
        "Invalid source-start witness binding"
      )

      mapping = clock["wall_mapping"]
      fit = clock["estimate"]
      vertices = Enum.map(fit["vertices"], fn [k, t] -> {fraction(k), fraction(t)} end)
      [observed_first, observed_last] = Enum.map(fit["probe_span_us"], &fraction/1)
      holdover = fraction(fit["holdover_rate"])
      indices = Enum.uniq([0, div(edge, 3), div(edge, 2), edge - 1]) |> Enum.sort()

      drift = if name == "audio", do: 35, else: -40

      failed =
        Enum.filter(indices, fn i ->
          device = add({180_000, 1}, ratio(i * 1_000_000 * den, num))
          a = sub(device, {2, 1})
          b = add(device, {2, 1})
          error = mul(high([{0, 1}, sub(observed_first, a), sub(b, observed_last)]), holdover)
          lo = sub(low(project_vertices(vertices, a)), error)
          hi = add(high(project_vertices(vertices, b)), error)
          outside_clock_interval?(device, lo, hi, origin, mapping, drift)
        end)

      %{
        state: "bounded",
        tested: length(indices),
        violations: length(failed),
        failed_samples: failed
      }
    end
  end

  defp project_vertices(vertices, point) do
    Enum.map(vertices, fn {rate, offset} -> add(mul(rate, point), offset) end)
  end

  defp outside_clock_interval?(device, lo, hi, origin, mapping, drift) do
    ground =
      integer(origin) +
        trunc_r(mul(sub(device, {180_000, 1}), ratio(1_000_000 + drift, 1_000_000)))

    lower =
      ground + integer(mapping["host_monotonic_us"]) - integer(mapping["wall_after_us"])

    upper =
      ground + integer(mapping["host_monotonic_us"]) - integer(mapping["wall_before_us"])

    floor_r(lo) > lower or ceil_r(hi) < upper
  end

  def restart_cutoff!(root) do
    produced =
      if File.exists?(Path.join(root, "source.json")),
        do: read(Path.join(root, "source.json")),
        else: %{}

    check!(produced["done"] != true, "Restart fixture already completed")
    retained_cutoff!(root)
  end

  defp retained_cutoff!(root) do
    descriptor = read(Path.join(root, "descriptor.json"))
    ack_path = Path.join(root, "ack.json")
    durable = if File.exists?(ack_path), do: read(ack_path)["receipt"], else: %{}

    start =
      {integer(durable["durable_sequence"] || "0"), integer(durable["durable_sample"] || "0")}

    names = File.ls!(root)
    check!(length(names) <= 100_064, "Independent spool metadata limit")
    check!(not Enum.any?(names, &String.ends_with?(&1, ".rec")), "Obsolete waveform spool record")

    records =
      names
      |> Enum.filter(&String.ends_with?(&1, ".batch"))
      |> Enum.reduce(%{}, fn name, all ->
        key =
          case Regex.run(~r/\A(0|[1-9][0-9]*)-(0|[1-9][0-9]*)\.batch\z/, name) do
            [_, q, sample] -> {integer(q), integer(sample)}
            _ -> raise "Invalid independent batch filename"
          end

        entries = independent_batch!(Path.join(root, name), descriptor)
        check!(hd(entries).first == key, "Independent batch filename mismatch")

        Enum.reduce(entries, all, fn entry, acc ->
          check!(not Map.has_key?(acc, entry.first), "Overlapping independent source batches")
          Map.put(acc, entry.first, entry)
        end)
      end)

    check!(map_size(records) <= 100_000, "Independent source record limit")
    {tail, visited} = independent_tail!(records, start, MapSet.new())

    Enum.each(records, fn {key, record} ->
      check!(
        covered_position?(record.ending, start) or MapSet.member?(visited, key),
        "Independent spool hole or mid-record durable boundary"
      )
    end)

    elem(tail, 1)
  end

  # This verifier uses only the published MBQ1/MEX1 bytes. It imports no Spool,
  # StreamCursor, FrameV1 or writer implementation.
  defp independent_batch!(path, descriptor) do
    %{type: :regular, size: size} = File.lstat!(path)
    check!(size in 45..262_440, "Invalid independent batch size")
    bytes = File.read!(path)
    body_size = byte_size(bytes) - 32
    <<body::binary-size(^body_size), digest::binary-size(32)>> = bytes
    check!(:crypto.hash(:sha256, body) == digest, "Corrupt independent spool batch")

    entries = decode_batch_body!(body, descriptor)
    assert_batch_continuity!(entries)
    entries
  end

  defp decode_batch_body!(<<"MBQ1", count::unsigned-big-32, rest::binary>>, descriptor)
       when count in 1..64, do: independent_entries!(rest, count, descriptor, [], 0)

  defp decode_batch_body!(_, _), do: raise("Invalid independent batch framing")

  defp assert_batch_continuity!([previous, entry | tail]) do
    check!(
      previous.kind == :frame and entry.kind == :frame and previous.config == entry.config and
        previous.ending == entry.first,
      "Invalid independent batch continuity/configuration"
    )

    assert_batch_continuity!([entry | tail])
  end

  defp assert_batch_continuity!(_), do: :ok

  defp independent_entries!(<<>>, 0, _, entries, _), do: Enum.reverse(entries)

  defp independent_entries!(
         <<length::unsigned-big-32, rest::binary>>,
         count,
         descriptor,
         entries,
         total
       )
       when count > 0 and length in 1..65_584 and byte_size(rest) >= length and
              total + length <= 262_144 do
    <<record::binary-size(^length), remaining::binary>> = rest
    entry = independent_record!(record, descriptor)
    independent_entries!(remaining, count - 1, descriptor, [entry | entries], total + length)
  end

  defp independent_entries!(_, _, _, _, _), do: raise("Invalid independent batch framing")

  defp independent_record!(
         <<"MEX1", 1, 0, 48::unsigned-big-16, handle::32, epoch::32, config::32,
           sequence::unsigned-big-64, sample::unsigned-big-64, count::unsigned-big-32,
           size::unsigned-big-32, 0::32, payload::binary>>,
         descriptor
       ) do
    check!(
      handle == source_handle!(descriptor["stream_id"]) and
        epoch == integer(descriptor["source_epoch"]) and config < 0xFFFFFFFF,
      "Invalid independent source frame"
    )

    check!(
      sequence < 0xFFFFFFFFFFFFFFFF and sample + count <= 0xFFFFFFFFFFFFFFFF,
      "Invalid independent source frame"
    )

    check_frame_payload!(descriptor, count, size, byte_size(payload))

    %{
      first: {sequence, sample},
      ending: {sequence + 1, sample + count},
      kind: :frame,
      config: config
    }
  end

  defp independent_record!(<<"MEX1", _::binary>>, _),
    do: raise("Invalid independent source frame")

  defp independent_record!(raw, _) do
    gap = JSON.decode!(raw)

    check!(
      is_map(gap) and
        Enum.sort(Map.keys(gap)) ==
          Enum.sort(~w(id first end first_sequence next_sequence irreversible cause)) and
        independent_id?(gap["id"], 92) and independent_id?(gap["cause"], 96) and
        gap["irreversible"] == true and gap_counters?(gap),
      "Invalid independent source gap"
    )

    canonical =
      "{" <>
        Enum.map_join(Enum.sort(gap), ",", fn {key, value} ->
          JSON.encode!(key) <> ":" <> JSON.encode!(value)
        end) <> "}"

    check!(canonical == raw, "Invalid independent source gap encoding")
    first = {integer(gap["first_sequence"]), integer(gap["first"])}
    ending = {integer(gap["next_sequence"]), integer(gap["end"])}

    check!(
      elem(ending, 0) >= elem(first, 0) and elem(ending, 1) > elem(first, 1),
      "Nonprogressing source gap"
    )

    %{first: first, ending: ending, kind: :gap, config: nil}
  end

  defp source_handle!("audio"), do: 1
  defp source_handle!("ecg"), do: 2
  defp source_handle!(_), do: raise("Invalid independent source stream")

  defp sample_width!("s16le"), do: 2
  defp sample_width!("s24le"), do: 3
  defp sample_width!("s32le"), do: 4
  defp sample_width!(_), do: raise("Unsupported independent native frame encoding")

  defp check_frame_payload!(descriptor, count, size, actual_size) do
    width = sample_width!(descriptor["encoding"])
    caps = descriptor["capabilities"]

    check!(
      count > 0 and count <= integer(caps["max_frame_samples"]) and
        size == actual_size and size == count * width * length(descriptor["channels"]) and
        size <= 65_536 and size <= integer(caps["max_payload_bytes"]),
      "Invalid independent source frame"
    )
  end

  defp independent_tail!(records, cursor, visited) do
    case Map.fetch(records, cursor) do
      {:ok, entry} -> independent_tail!(records, entry.ending, MapSet.put(visited, cursor))
      :error -> {cursor, visited}
    end
  end

  defp covered_position?({q, sample}, {dq, ds}), do: q <= dq and sample <= ds

  defp independent_id?(value, limit),
    do:
      is_binary(value) and byte_size(value) in 1..limit and
        Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  defp gap_counters?(gap) do
    Enum.all?(~w(first end first_sequence next_sequence), fn key ->
      is_binary(gap[key]) and Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, gap[key]) and
        integer(gap[key]) <= 0xFFFFFFFFFFFFFFFF
    end)
  end
end
