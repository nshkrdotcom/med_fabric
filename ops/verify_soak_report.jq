# Report-level identity proof complements detached_artifacts.exs byte verification.
def hex($length): type == "string" and test("^[0-9a-f]{" + ($length|tostring) + "}$");
# Expectations come from the verified input closure, before opening this report.
def package_identity:
  .key as $name | .value as $p | $expected[0].packages[$name] as $e |
  ($p | keys | sort) == ["build", "origin", "prepared", "requirement", "sha256", "source_revision", "version"] and
  ($p.sha256 | hex(64)) and ($p.source_revision | hex(40)) and
  $p == ($e | {build,origin,prepared,requirement,sha256,source_revision,version}) and
  ($p.origin == "candidate" or $p.origin == "released") and
  (if $p.build == "weld" then
    ($p.prepared | keys | sort) == ["identity", "release_sha256"] and
    ($p.prepared.identity | hex(64)) and ($p.prepared.release_sha256 | hex(64))
   else $p.build == "mix" and $p.prepared == null end);
def installed_evidence:
  . as $report | (.installed_artifacts | sort_by(.role)) as $installed |
  ($expected | length) == 1 and
  $expected[0].schema == "medfabric.detached_verified.v3" and
  $expected[0].expected_keys == ["med_ex","med_ex_opus","med_ex_rtc","mf_exam","mf_handheld","mf_preview"] and
  (.artifact_manifest_sha256 | hex(64)) and .artifact_manifest_sha256 == $expected[0].manifest_sha256 and
  (.registry == "candidate" or .registry == "official") and
  .registry_origin.kind == .registry and
  (if .registry == "official" then .registry_origin.url == "https://repo.hex.pm"
   else (.registry_origin.url | type == "string" and
     (test("^https://[^/?#@[:space:]]+(/[^?#@[:space:]]*)?$") or
      test("^http://(localhost|127\\.0\\.0\\.1)(:[0-9]+)?(/[^?#@[:space:]]*)?$")) and
     (test("^https://repo\\.hex\\.pm\\.?(:[0-9]+)?(/|$)"; "i") | not)) end) and
  ($installed | map(.role)) == ["exam", "handheld", "preview"] and
  (all($installed[];
    (.lock_sha256 | hex(64)) and
    (.packages | keys | sort) ==
      (if .role == "exam" then ["med_ex", "mf_exam"]
       elif .role == "handheld" then ["med_ex", "mf_handheld"]
       else ["med_ex", "med_ex_opus", "med_ex_rtc", "mf_preview"] end) and
    (all(.packages | to_entries[]; package_identity)))) and
  ([$installed[].packages | to_entries[]] | group_by(.key) |
    length == 6 and all(.[]; ([.[].value] | unique | length) == 1));

# A full report is independently rejected if timing capture was incomplete.
def natural: type == "number" and . >= 0 and floor == .;
def collector_complete:
  .schema == "medfabric.timings.v1" and .status == "complete" and
  .dropped_events == 0 and .pending_events == 0 and
  (.written_events | natural and . > 0 and . <= 250000) and
  (.capacity | natural and . > 0 and . <= 4096);
def timing_series($soak):
  (if $soak.forced_reconnect == null then []
   else ["retirement", "prefix_confirmation"] end) as $reconnect |
  (["checkpoint", "writer_checkpoint", "authorization", "submission",
    "physical_commit", "projection", "successor_open", "first_durable"] + $reconnect) as $required |
  ($soak.performance.sampled_timings | type == "array" and length > 0) and
  ([$soak.performance.sampled_timings[] | [.stream, .stage]] as $observed |
    ([("audio", "ecg") as $stream | $required[] | [$stream, .]] - $observed | length) == 0) and
  (all($soak.performance.sampled_timings[];
    (.count | natural and . > 0) and
    (.p50_us | natural) and (.p95_us | natural) and
    (.p99_us | natural) and (.max_us | natural) and
    .p95_us >= .p50_us and .p99_us >= .p95_us and .max_us >= .p99_us));
def custody_point($maximum):
  (.produced_watermark | natural and . <= $maximum) and
  (.local_spooled_lower_bound | natural and . <= $maximum) and
  (.server_durable | natural and . <= $maximum) and
  (.confirmed_wire | natural and . <= $maximum) and
  (.generation | natural and . > 0) and
  (.local_spool_observed | type == "boolean");
def reconnect_evidence:
  (($ARGS.named.reconnect // "0") | tonumber) as $requested |
  if $requested == 0 then .forced_reconnect == null
  else
    . as $soak | .forced_reconnect as $reconnect |
    ($requested == 400 or $requested == 1700) and
    $reconnect.at_seconds == $requested and
    $reconnect.mechanism == "owned_tls_proxy_disconnect" and
    $reconnect.executable_kind == "installed-candidate" and
    $reconnect.status == "complete" and $reconnect.source_continued == true and
    ($reconnect.capture_ms | natural and . >= ($requested * 1000)) and
    ($reconnect.started_at_ms | natural and . > 0) and
    ($reconnect.outage_ms | natural and . >= 1100) and
    ($reconnect.settled_capture_ms | natural) and
    ($reconnect.settled_capture_ms - $reconnect.capture_ms) >= $reconnect.outage_ms and
    ($reconnect.settled_capture_ms - $reconnect.capture_ms) <= 20000 and
    $reconnect.settled_capture_ms < ($soak.requested_seconds * 1000) and
    (all(["before", "during", "after"][];
      ($reconnect[.] | keys | sort) == ["audio", "ecg"])) and
    (all(["audio", "ecg"][];
      . as $role |
      $soak.streams[$role].samples as $maximum |
      $reconnect.before[$role] as $before |
      $reconnect.during[$role] as $during |
      $reconnect.after[$role] as $after |
      ($before | custody_point($maximum)) and
      ($during | custody_point($maximum)) and
      ($after | custody_point($maximum)) and
      $before.local_spool_observed == false and $after.local_spool_observed == false and
      $before.local_spooled_lower_bound == $before.confirmed_wire and
      $after.local_spooled_lower_bound == $after.confirmed_wire and
      $during.local_spool_observed == true and
      $during.confirmed_wire <= $during.server_durable and
      $during.server_durable <= $during.local_spooled_lower_bound and
      $during.produced_watermark <= $during.local_spooled_lower_bound and
      $during.produced_watermark > $before.produced_watermark and
      $during.confirmed_wire >= $before.confirmed_wire and
      $after.produced_watermark >= $during.produced_watermark and
      $after.confirmed_wire >= $during.local_spooled_lower_bound and
      $after.generation > $before.generation and
      $after.generation >= $during.generation))
  end;
def audio_point:
  .connected == true and
  (.trackId | type == "string" and length > 0) and
  (.ssrc | type == "string" and test("^[0-9]+$")) and
  (.packets | natural) and (.bytes | natural) and (.decodedSamples | natural) and
  (.concealedSamples == null or (.concealedSamples | natural));
def audio_content($silence):
  type == "array" and length == 8 and
  all(.[]; (.rms | type == "number" and . >= 0) and
    (.correlation | type == "number" and . >= 0 and . <= 1.000001)) and
  (if $silence then all(.[]; .rms <= 0.01)
   else ([.[] | select(.rms > 0.01 and .correlation >= 0.55)] | length >= 5) end);
def audio_delta($previous; $point):
  $point.trackId == $previous.trackId and $point.ssrc == $previous.ssrc and
  $point.packets > $previous.packets and $point.bytes > $previous.bytes and
  $point.decodedSamples > $previous.decodedSamples and
  (if $point.concealedSamples != null and $previous.concealedSamples != null then
    ($point.concealedSamples >= $previous.concealedSamples) and
    (($point.decodedSamples - $previous.decodedSamples) >
      ($point.concealedSamples - $previous.concealedSamples))
   else true end) and
  ($point.contentSampleRate | type == "number" and . > 0) and
  ($point.content | audio_content($point.verdict.status == "silence"));
def preview_evidence($outage):
  .startedAt as $started |
  .status == "complete" and .stopped == true and
  has("firstFailure") and .firstFailure == null and
  (.stopReason == "source_complete" or .stopReason == "coordinator") and
  (.elapsedMs | type == "number" and . >= 1700000) and
  ($started | natural and . > 0) and
  (.observations | type == "array" and length >= 2) and
  (reduce .observations[] as $point
    ({previous: null, valid: true, active_ms: 0, last_outage: null, resumed_at: null};
     ($point.verdict.status) as $status |
     ($point.elapsedMs - (.previous.elapsedMs // $point.elapsedMs)) as $interval |
     .valid = (.valid and
       ($point.elapsedMs | natural) and
       ($point.atMs == ($started + $point.elapsedMs)) and
       (.previous == null or ($interval > 0 and $interval <= 5000)) and
       (if $status == "startup" then
          .previous == null and ($point | audio_point)
        elif $status == "stream_changed" then
          .previous != null and ($point | audio_point) and
          ($point.trackId != .previous.trackId or $point.ssrc != .previous.ssrc)
        elif $status == "upstream_inactive" then
          true
        elif $status == "controlled_transport_outage" then
          $outage != null and .previous != null and
          $point.atMs >= $outage.started_at_ms and
          $point.atMs < ($outage.started_at_ms + 20000) and
          ($point.verdict.cause as $cause | ["peer_disconnected", "missing_audio_identity",
            "rtp_stalled", "concealment_only", "synthetic_content_mismatch"] | index($cause) != null)
        elif $status == "progress" or $status == "silence" then
          .previous != null and ($point | audio_point) and
          audio_delta(.previous; $point) and
          $point.verdict.intervalMs == $interval and
          $point.verdict.packets == ($point.packets - .previous.packets) and
          $point.verdict.bytes == ($point.bytes - .previous.bytes) and
          $point.verdict.samples == ($point.decodedSamples - .previous.decodedSamples)
        else false end)) |
     .active_ms += (if $status == "progress" or $status == "silence" then $interval else 0 end) |
     (if $status == "controlled_transport_outage" then
        .last_outage = $point.atMs | .resumed_at = null
      elif $status == "progress" and .last_outage != null and .resumed_at == null then
        .resumed_at = $point.atMs
      else . end) |
     .previous = $point) |
    .valid and .active_ms >= 1600000 and .previous.elapsedMs >= 1700000 and
    (.last_outage == null or (.resumed_at != null and .resumed_at < ($outage.started_at_ms + 20000))));

installed_evidence and
.schema == "medfabric.acceptance.v2" and .storage_revision == 4 and .runner == "elixir-native" and
.passed == true and .diagnostic_only != true and .required_suites == ["soak"] and .skipped_required == [] and
.bounds_respected == true and
(.measured_maxima | keys | sort) == (.configured_limits | keys | sort) and
(.configured_limits | keys | sort) ==
  ["frame_bytes", "metadata_records", "pending_bytes", "pending_frames", "spool_bytes", "wire_frame_bytes"] and
.configured_limits.frame_bytes == 65536 and .configured_limits.wire_frame_bytes == 65584 and
.configured_limits.pending_bytes == 262144 and .configured_limits.pending_frames == 16 and
.configured_limits.spool_bytes == 67108864 and .configured_limits.metadata_records == 100000 and
(.configured_limits as $limits | [.measured_maxima | to_entries[] |
  (.value | type) == "number" and .value >= 0 and .value <= $limits[.key]] | all) and
(.scenarios.soak as $soak |
  $soak.requested_seconds == 1740 and $soak.stage == "complete" and
  $soak.client_exit == 0 and $soak.progress.state == "sealed" and
  $soak.streams.audio.samples == 83520000 and $soak.streams.ecg.samples == 435000 and
  $soak.raw_payload_digests == $soak.oracle_payload_digests and
  ($soak.raw_payload_digests | keys | sort) == ["audio", "ecg"] and
  $soak.performance.failures == [] and $soak.performance.sustained_lag_check_possible and
  $soak.performance.policy.sample_interval_ms == 5000 and
  $soak.performance.policy.warmup_ms == 10000 and
  $soak.performance.policy.startup_budget_ms == 15000 and
  $soak.performance.policy.lag_budget_ms == 2000 and
  $soak.performance.policy.consecutive_limit == 2 and
  ($soak.performance.collector | collector_complete) and
  timing_series($soak) and
  ($soak | reconnect_evidence) and
  ($soak.reclamation as $r |
    ($r.streams | keys) == ["audio", "ecg"] and
    $r.streams.audio.source_records == 87000 and $r.streams.ecg.source_records == 17400 and
    $r.source_records == ($r.streams.audio.source_records + $r.streams.ecg.source_records) and
    $r.visits == ($r.streams.audio.visits + $r.streams.ecg.visits) and
    $r.streams.audio.visits >= (($r.streams.audio.source_records / 5) | ceil) and
    $r.streams.ecg.visits >= $r.streams.ecg.source_records and
    (all($r.streams[]; (.visits | type) == "number" and (.visits | floor) == .visits and
      .visits <= 2 * .source_records and .remaining_bytes == 0)) and
    $r.max_visits == ($r.source_records * 2) and $r.visits <= $r.max_visits) and
  (if $preview == "isolated" then
    .preview_role_isolation_verified == true and ($soak.preview | preview_evidence($soak.forced_reconnect))
   else $preview == "off" and $soak.preview.enabled == false end))
