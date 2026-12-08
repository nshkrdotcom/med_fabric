# Changelog

## [0.6.1] - 2026-12-06

- Preserve single-record reconciliation state on SQL refusal and fail closed
  on a missing unlink acknowledgement during abandoned-chunk reclamation.

- Retain exact stream charges and fences through uncertain effects, retry
  checked manifest retirement, and distinguish bounded evidence inspection.
- After checked writer retirement, fence only the stream with an unsubmitted
  or commit-unknown settlement projection; retain its resource charge until
  exact prefix reconciliation and fail-stop for unproved custody.
- Preserve retired finalizer state across failed due-row polling; stop for
  cold recovery when the work-arm commit outcome is unknown.
- Add a real finalizer-process regression for result/DOWN and same-scan refill.
- Qualification of this candidate is pending; prior results do not qualify it.

## [0.6.0] - 2026-12-05

- Require `med_ex ~> 0.7.0` and compose updated Domain, Store, and Interop
  components.
- Restructure OTP supervision into a two-level tree with `DeviceRootLock`
  runtime epoch binding, isolated background workers, and Endpoint last.
- Add S1 sealed-layout startup eligibility for eligible single-fence terminal
  streams, bounded post-readiness async read-only scrub in
  `ChunkReclamationWorker`, and durable `recovery_state='blocked'` inhibit
  (exit 78) on confirmed historical integrity contradiction.
- Wire offline `AcquisitionRecovery.block_inventory/3`,
  `verify_inventory_file/2`, `reconcile_file/3`, and `ops/recovery.exs` for
  streaming `MFRI4` inventory and native cluster/timeline/LSN backup-cut
  restore authorization; remove legacy in-memory `inventory/1` and
  `verify_aggregate/3`.
- Harden `DeviceRootLock`, `AcquisitionIngress`, `AcquisitionSocket`, and
  `AcquisitionFinalizer` against opening/connection races and ordinary-pool
  starvation, and add browser lost-create reload and crash-recovery coverage.

## [0.5.0] - 2026-12-03

- Replace physical capture with revision-4 inline chunks, exact predecessor
  references and authenticated range playback; keep SQL, wire, receipt and spool
  revision 3 and package versions unchanged.
- Separate short authorization/projection transactions from every storage
  barrier; enforce canonical acquisition/session/attempt lock order and an
  explicit heartbeat NO KEY UPDATE mode. Retry completed 55P03 only once in the
  failed phase's original budget.
- Serialize open takeover and single-use effect authorization under the root
  gate, preserve local deadlines through owner DOWN, and suppress late replies.
- Extract pure root gate/ledger/control policies and cohesive Store authority,
  effects, attempts and settlement helpers. Add reconciled automatic maintenance
  with explicit durable receipt/predecessor/reader/frozen/unknown evidence pins.
- Add actual chunk-fsync endpoint isolation, two-connection SQL ordering,
  reclamation/restored-snapshot/cleanup-VM-crash regressions and production
  per-operation timings. Runtime and installed qualification remain separate.


- Require MedEx ~> 0.6.0 and use shared frame, planner and root/UID contracts.
- Inject control admission, use managed read pools, add request-owned playback
  reservations and bounded FD verification for playback and restore.
- Propagate finalization deadlines, reconcile unknown outcomes and reuse only
  physically proved unused settlement reservations. Fix explicit-root expiry.
- Give Preview close an 11-second HTTP budget and preserve unknown quarantine.
- Validate root admission budgets before filesystem/lock ownership effects.
  Invalid configuration is a known startup refusal.
- Keep one finalization scan per second; remove ineffective wake calls, their
  global ETS table and unused scanner state. Start recovery through its owner
  and remove redundant manifest and socket forwarding state.
- Fence optional browser monitoring by connection incarnation, bound requests
  and schedule polls after completion so stale callbacks cannot restore media
  or close a replacement peer.
- Fence Talkback peer events, negotiation failures and signaling callbacks so
  an old peer cannot close its replacement within the same call.
- Keep installed asset revision 0.5.0 and refresh the `exam.js` hash. Clinical
  `acquisition.js` and worklet bytes remain unchanged. Revised-source PostgreSQL
  body-size and retained-resource measurements still require qualification.

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0] - 2026-12-01

### Breaking changes

- Require Fabric acquisition v3 and MedEx 0.5.0, with fresh SQL, root and
  manifest namespaces. Remove the obsolete recorder and accepted-progress
  replies; earlier data layouts are not supported.
- Remove transport observation history, persistent manifest staging and
  production fault-barrier selectors.
- Read installed runtime settings from deployment JSON and referenced
  credential files, replacing the environment-based lab configuration.

### Acquisition and finalization

- Stage waveform groups without SQL. Authorize each immutable checkpoint with
  separate absolute admission and outcome-wait deadlines, then acknowledge
  the exact durable receipt on the current binding. Coalesce superseded
  receipts without regressing credit and include verified ancestry on handoff.
- Separate control and effect pools, reserve root permits before checkout and
  enforce cumulative source, metadata and closure budgets. Use the nonqueueing
  effect pool for observational authorization and binding checks.
- Cap stream credits by writer pending limits. Drain explicitly at zero credit,
  keep browser capture within its 30-buffer pool and report visibility or
  context loss as an interruption.
- Persist the pending PLX inventory across reconnects so the source can replay
  missing events against the same declaration.
- Freeze one bounded immutable input at finalization. Verify terminal artifacts
  and promotion digests outside SQL, then promote one content-addressed
  manifest in a short transaction. Polls read persisted status.
- Log sanitized causes for ingress, authorization, checkpoint, settlement,
  verification and optional Preview failures.

### Clinical review and media

- Preserve atomic native review and outbox acceptance independently of export.
  Load verified ECG review segments on explicit request.
- Bound optional media by exact source and use a fresh bounded HTTP/1 connection
  for each Preview signaling operation to avoid idle-socket retirement races.
  Preserve no-retry semantics and the independent lossy feed pool.
- Refresh browser asset checksums, tests and integration documentation.

## [0.3.0] - 2026-11-26

### Breaking changes

- Unify browser microphone, paired waveform and event acquisition under revision-2
  source authority, explicit fenced writers, canonical receipts and manifests.
- Remove the browser WAV recorder, SDK asset route and in-process media path;
  retain bounded Exam-owned worklet capture, verified segment playback and
  independently authorized direct talkback.
- Move clinical validation to pure Domain and durable SQL ownership to explicit
  Store operations. Commit native decision, observations and delivery intent
  atomically without FHIR mapping or destination availability.
- Add pinned, attempt-bound delivery with distinct blocked, unresolved, retryable,
  conflict and confirmed states and safe dispatch/confirmation predicates.
- Replace upgrade SQL with one fresh revision-2 schema, immutable deployment UUID,
  root ownership and fail-closed restore/startup requirements.
- Keep one Weld monolith containing Exam, Domain, Store and Interop; consume
  med_ex ~> 0.4.0 without optional provider dependencies.

### Hardening

- Settle expired unsent outbox claims only from coherent never-dispatched history
  and preserve late-sender fencing after dispatch.
- Isolate `DeliveryWorker` and `AcquisitionExpiry` behind `Endpoint` while
  retaining core dependency failure fencing; reject SQL-unrepresentable frame
  positions before credit or writer effects.
- Make browser finish, reconnect and producer cleanup single-owner and idempotent,
  binding replies to exact operations and fingerprints.
- Sanitize host/dependency logs and expected startup failures, remove the
  internal Barrier module from ExDoc module groups, and update third-party
  dependency floors to latest compatible Hex releases.

### Tests and operations

- Add native acceptance, source authority, browser, recovery, schema, log
  privacy and outbox tests; update source lanes, release inventory and
  qualification instructions.
- Add a regression for refusing incompatible database table sets without
  changing retained rows.
- Formal native/service/fault/detached/soak gates must pass before publication.
- Use maintained signed candidate preparation, verified installed-artifact
  reuse and separate development and release qualification paths.

## [0.2.1] - 2026-11-26

- Report clinical ineligibility separately from a concurrent review change.
- Use shared durable receipt progression, retire the writer after a failed scoped transaction, and report FHIR mapping failures separately.

## [0.2.0] - 2026-11-25

- Reject empty Preview signing credentials and include the hardening guides in projected package docs.
- Support file-based deployment configuration (`/etc/med_fabric/exam.json`).
- Remove the legacy Membrane `:ratio` Git override now that `med_ex_opus ~> 0.2.0` uses a standalone C `libopus` Port encoder, allowing combined Mix projects to resolve cleanly from Hex.
- Require `med_ex ~> 0.3.0` (and `med_ex_opus ~> 0.2.0`, `med_ex_rtc ~> 0.2.0` when legacy media is enabled).

## [0.1.1] - 2026-11-25

- Verify segment occurrence, contiguous review coverage, and fenced capacity completion.
- Enable host-fenced 15-frame pipelined batching (`checkpoint_ms: :manual`), remove redundant finalization scans while preserving full byte verification on crash recovery and review, and emit `:telemetry` checkpoint timings.
- Allow one active acquisition per encounter and profile, admit supported nonzero source epochs, and derive synthetic clock validity from the observed probe span.
- Restart the optional preview relay without restarting the database pool or active capture writers. Keep live ECG available without a sidecar.
- Require MedEx 0.2.1.

All notable changes to `mf_exam` will be documented in this file.

## [0.1.0] - 2026-11-24

- Initial Hex release of the Med Fabric Exam server (`mf_exam`), composing `mf_domain`, `mf_store`, and `mf_interop` into a standalone Phoenix + LiveView application.
- Paired acoustic/ECG and PLXS spot-check device admission, TLS replay ingestion, durable PostgreSQL acceptance, and idempotent HL7 FHIR R4 delivery.
- Two-way WebRTC browser talkback, lossless 48 kHz mono PCM16LE WAV capture, and optional isolated `mf_preview` monitoring gateway.
- Consumes public `med_ex ~> 0.2.0` from Hex with standalone HexDocs navigation and guides.

[0.3.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_exam-v0.2.1...mf_exam-v0.3.0
[0.2.1]: https://github.com/nshkrdotcom/med_fabric/compare/mf_exam-v0.2.0...mf_exam-v0.2.1
[0.2.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_exam-v0.1.1...mf_exam-v0.2.0
[0.1.1]: https://github.com/nshkrdotcom/med_fabric/compare/mf_exam-v0.1.0...mf_exam-v0.1.1
[0.1.0]: https://github.com/nshkrdotcom/med_fabric/releases/tag/mf_exam-v0.1.0

[0.4.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_exam-v0.3.0...mf_exam-v0.4.0
