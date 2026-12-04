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

def exact_coverage:
  (.spans + .gaps | sort) as $ordered |
  ([$ordered[] | select(.[0] >= .[1])] | length) == 0 and
  (reduce $ordered[] as $span (0; if . == $span[0] then $span[1] else error("noncontiguous coverage") end)) == .samples;

(if $ARGS.named.suite == "paired" then
  (.installed_artifacts == null or installed_evidence) else installed_evidence end) and
.schema == "medfabric.acceptance.v2" and .storage_revision == 4 and
.runner == "elixir-native" and .passed == true and .diagnostic_only != true and .skipped_required == [] and
(.required_suites | sort) ==
  (if $ARGS.named.suite == "paired" then ["paired"] else ["browser-microphone", "paired", "spot-check"] end) and
.bounds_respected and .raw_payload_digests == .oracle_payload_digests and
(.configured_limits == {pending_frames:16,pending_bytes:262144,spool_bytes:67108864,
  frame_bytes:65536,wire_frame_bytes:65584,metadata_records:100000}) and
(.measured_maxima | keys | sort) == (.configured_limits | keys | sort) and
.clock_holdout_violations == 0 and .duplicate_logical_frames == 0 and
.unknown_command_outcome_exercised == true and .command_mutations == 1 and
.independent_command_applied_with_monitor_stalled == true and
.scenarios["command-recovery"].command_outcome_reconciled == true and
.scenarios["command-recovery"].coverage.audio.samples == 960000 and
.scenarios["command-recovery"].coverage.ecg.samples == 5000 and
(.monitor_checked_samples > 0 and .monitor_skipped_samples >= 0 and
 .monitor_checked_samples + .monitor_skipped_samples == 2880000) and
.monitor_trace_digest == .monitor_oracle_trace_digest and
.sibling_stall_audio_receipts > 0 and .sibling_stall_lease_extension_ms > 0 and
.preview_role_isolation_verified and .preview_os_process_killed and
.scenarios.baseline.coverage.audio.samples == 2880000 and
.scenarios.baseline.coverage.ecg.samples == 15000 and
([.scenarios.baseline.clock_holdouts[] | .tested > 0 and .violations == 0] | all) and
(.scenarios as $s | ["local-monitor-stall", "local-monitor-kill", "local-monitor-startup"] |
  all(.[]; $s[.].coverage.audio.samples == 288000 and $s[.].coverage.ecg.samples == 1500)) and
.scenarios.baseline.browser_review_verified and
.scenarios["source-gap"].browser_review_verified and
.scenarios["source-gap"].coverage.audio.gaps == [[1920, 2020]] and
.scenarios["multi-sequence-gap"].coverage.audio.gaps == [[1920, 2220]] and
.scenarios["rational-s24"].coverage.audio.samples == 89 and
.scenarios["source-reset"].coverage.ecg.samples == 75 and
.scenarios["source-reset"].review_decision == "repeat" and
.scenarios["spool-capacity"].coverage != null and
(.configured_limits as $limit | [.measured_maxima | to_entries[] | .value <= $limit[.key]] | all) and
(.scenarios as $cases |
  ["baseline", "local-monitor-startup", "local-monitor-stall", "local-monitor-kill", "local-monitor-stop", "source-gap", "multi-sequence-gap", "rational-s24", "staged_before_checkpoint", "durable_before_projection",
   "journal_sync", "chunk_append", "chunk_preamble_sync", "chunk_directory_sync", "manifest_install", "db_completion", "spool-capacity",
   "source-reset", "handheld-restart", "command-recovery"] |
  map($cases[.] | .raw_payload_digests == .oracle_payload_digests and
      .duplicate_logical_frames == 0 and ([.coverage[] | exact_coverage] | all)) | all) and
([.processes[] | select(.name == "exam-mix" and .exit == 137)] | length) >= (if $ARGS.named.suite == "paired" then 5 else 6 end) and
([.processes[] | select(.name == "preview-mix" and .exit == 137)] | length) >= 1 and
([.processes[] | select(.name == "handheld-mix" and .exit == 137)] | length) >= 1 and
.scenarios["installed-process-fault"].real_process_kill and
.scenarios["installed-process-fault"].executable_kind == "installed-candidate" and
(.fault_builds | length > 0 and all(.[]; .classification == "instrumented-test-build" and .unchanged_installed_candidate == false and (.modules | length == 3))) and
.scenarios.manifest_install.frozen_bytes_preserved and
.scenarios.db_completion.frozen_bytes_preserved and
(.scenarios["network-denials"].checked |
  sort == ["competing_producer","conflicting_replay","descriptor_mismatch","duplicate_json","mismatched_epoch","nonzero_epoch",
           "stale_generation","swapped_number","wrong_encounter"]) and
.scenarios["handheld-restart"].second_owner_refused and
(.scenarios["handheld-restart"] | .coverage.audio.samples == .synchronized_cutoffs.audio and
  .coverage.ecg.samples == .synchronized_cutoffs.ecg) and
(if .required_suites == ["paired"] then true else
(.scenarios.plx | .local_ingestion_before_ack and .committed_event_replayed and
  .early_final_inventory and .actual_hapi_loss_readback and (.event_ids | unique | length) == 2) and
(.fhir_external_ids | length == 2 and ([.[].remote] | unique | length) == 2) and
(.scenarios["browser-microphone"] | .actual_browser_playback and .encounter_scope and .recording)
end)
