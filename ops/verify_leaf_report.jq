def coverage:
  (.spans + .gaps | sort) as $ordered |
  all($ordered[]; .[0] >= 0 and .[1] > .[0]) and
  (reduce $ordered[] as $part (0; if . == $part[0] then $part[1] else error("coverage discontinuity") end)) == .samples;
def captured:
  .raw_payload_digests == .oracle_payload_digests and
  (.raw_payload_digests | keys | sort) == ["audio","ecg"] and
  .duplicate_logical_frames == 0 and all(.coverage[]; coverage) and
  all(.clock_holdouts[]; .violations == 0);
.schema == "medfabric.acceptance.v2" and .storage_revision == 4 and
.runner == "elixir-native" and .passed == true and .skipped_required == [] and
.required_suites == [$suite] and (.processes | length > 0) and
all(.processes[]; .exit != null and .cleanup == "complete") and
(if $suite == "fault" then
  ($fault | split(".")[0]) as $case |
  (.scenarios[$case] | captured) and
  .scenarios[$case].executable_kind == "instrumented-test-build" and
  (.fault_builds | length > 0 and all(.[];
    .classification == "instrumented-test-build" and .unchanged_installed_candidate == false))
elif $suite == "checkpoint-recovery" then
  (.scenarios.durable_before_projection | captured) and (.scenarios.journal_sync | captured)
elif $suite == "command-recovery" then
  (.scenarios["command-recovery"] | captured and .command_outcome_reconciled)
elif $suite == "paired-restart" then
  (.scenarios["source-reset"] | captured) and
  (.scenarios["handheld-restart"] | captured and .second_owner_refused and
    .coverage.audio.samples == .synchronized_cutoffs.audio and
    .coverage.ecg.samples == .synchronized_cutoffs.ecg)
elif $suite == "paired-baseline" then
  (.scenarios.baseline | captured and .coverage.audio.samples == 2880000 and
    .coverage.ecg.samples == 15000)
elif $suite == "paired-faults" then
  (.scenarios["network-denials"].checked | length >= 9) and
  (.scenarios["local-monitor-stall"] | captured) and
  (.scenarios["local-monitor-kill"] | captured)
else false end)
