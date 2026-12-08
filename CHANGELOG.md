# Changelog

## [0.6.1] - 2026-12-06

- Preserve unchanged single-record settlement reconciliation state on SQL refusal.
- Fail closed when a snapshotted abandoned chunk disappears after maintenance
  enters its destructive phase.

- Prioritize physical settlement retirement over bounded, rotating SQL-only
  retries; page cold interrupted-run normalization and reject stranded tokens.
- Advance the scrub cursor after checked gate contention and attempt every
  held gate's cleanup without concealing unknown acknowledgement.
- Keep uncertain HTTP retirement paused across queued work messages.

- Require the pinned native transaction command acknowledgement before
  reporting commit or rollback, distinguish exact admission checkout refusal,
  clamp setup lock waits and retain vanished unpublished evidence as unavailable.

- Release acquisition-wide custody only after aggregate stream retirement;
  exclude tracked settlement IDs before selecting the bounded due page.
- Check the original transaction cutoff after callback and retain unproved
  source admission custody. Preserve enumerated-file read refusal.
- Share the delivery cutoff with HTTP confirmation, retain uncertain transport
  retirement and fence delayed browser operation/lease timers and recovery cutoff.
- Refuse rearm with a retained gate; bound trace projection and retain abnormal
  paired upload retirement uncertainty.

- Retain unconfirmed source custody and check exact rearm, gate and admission
  outcomes; do not authorize restore from scalar metadata.
- Stream allocation records under the existing root scope, bound config reads,
  retain timed-out preview slots, pause delivery on unconfirmed HTTP owner
  retirement, and observe exact Gun process retirement. Bound spool reads.
- Permit exact inventory publication retry only under existing offline exclusion.

- Fence duplicate settlement results, retain partial-open writer ownership and
  run structural recovery on runtime startup. Bound allocation admission by
  the original cutoff and scope scrub/review evidence reads.
- Carry verified sealed-layout evidence into manifest reconstruction; require
  native backup proof before offline restore authorization. Preserve exact
  inventory publication retry and reject incomplete FHIR responses.
- Move preview authority lookup out of the gateway and attempt both handheld
  cleanup obligations before reconnect.
- Separate checked settlement retirement from SQL finish reconciliation; bind
  operator rearm to the exact session and deployment.
- Prepare the coordinated six-package release and align SDK requirements.
- Improve settlement run-arm readback, sealed candidate identity checks and
  finalizer polling state preservation; exact parked-run rearm at the Store layer.
- Qualification of this candidate is pending; prior results do not qualify it.

## [0.6.0] - 2026-12-05

- Require `med_ex ~> 0.7.0`; adopt bounded `CanonicalJSON.decode/2`, shared
  `RootLock` custody, checked `install_immutable/4`, and S1
  `inspect_sealed_layout/4`.
- Store: enforce PostgreSQL durability policy in `after_connect`, typed
  ordinary/urgent/effects lanes, typed `Postgres.write/3` rollback/unknown
  taxonomy, stored `artifact_key`, atomic SQL-only settlement expiry and
  durable run arming, streaming 20-table `MFRI4` recovery inventory, native
  cluster/timeline/LSN backup-cut `Recovery.reconcile_offline/3`, and
  `DeviceCommands.request/6` idempotency with exhausted-readback persistence.
  Remove legacy in-memory `Recovery.inventory/1` and `verify_aggregate/4`.
- Exam: two-level OTP supervision with root-bound runtime epoch, S1 sealed-layout
  startup eligibility, bounded post-readiness async read-only scrub with durable
  `recovery_state='blocked'` inhibit (exit 78), and non-listening offline
  `ops/recovery.exs` CLI (`status`, `block`, `inventory`, `verify`, `reconcile`).
- Handheld: exclusive `Spool` `flock` before immutable `identity.json` and
  separate `source_started.json` producer witness, frozen continuation without
  producer startup, and permanent exit status `78` on integrity/config refusal.
- Interop & Preview: pinned Req/Finch monotonic cutoff transport and Ed25519
  `DestinationAudit` settlement transitions; remove Preview `preview_slot` and
  fail-stop the disposable Preview OS domain on unproved native owner loss.

## 0.5.0 - 2026-12-03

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


- Adopt MedEx 0.6.0 shared signal, frame, planner and strict root/UID contracts;
  remove duplicate host UID modules and migrate real ingestion/spool callers.
- Inject Store control admission and route managed reads through the effect
  pool while preserving authorization and exact transaction caller ownership.
- Bound playback lifetime and file reads, reserve root capacity, reuse proved
  unused settlement fences and carry absolute finalization deadlines through
  mutation/reconciliation. Enforce the explicit serialized manifest body cap.
- Require RTC 0.3.2 and complete Preview/Gateway close proofs with separate
  cleanup budgets. Retain Opus 0.4.0 and atomically own Preview ticket rows.
- Scope migration serialization to the target schema and preserve unknown
  FHIR outcomes when transport raises after invocation.
- Isolate independent tests with private owners and OTP trace sessions; keep
  shared host, logging, environment and physical-volume tests serialized.
- Fix explicit-context expiry; add deterministic fault, readiness and physical
  ENOSPC harnesses without changing clinical, receipt or revision-3 schema rules.
- Replace the versioned launcher with selected qualification and exact v3
  provenance, independent installed consumers, native setup and local relay proof.
- Keep original SVG, SQL and golden bytes. New dependency locks, Weld outputs,
  runtime results and release qualification must be produced on the local host.

## 0.4.0 - 2026-12-01

### Breaking changes

- Adopt Fabric acquisition v3, MedEx 0.5.0, SQL/root/manifest revision 3 and the
  current immutable batch spool. Earlier control, schema, artifact and spool
  readers are removed. Preserve existing evidence and provision fresh namespaces.
- Remove accepted-progress replies and obsolete SDK RPC callers. Only an exact
  durable receipt projected under current authority acknowledges waveform data.
- Remove persistent manifest staging and first-admitted transport observations.
  The frozen acquisition input and promoted manifest retain native evidence,
  not an equivalent network-arrival audit history.

### Acquisition and recovery

- Preserve local failure codes through Handheld reconnect, interruption and
  qualification results. Report acquisition, storage and verification failure
  origins through Logger without exposing credentials or source data.

- Stage waveform groups without SQL, then authorize each immutable checkpoint
  with its original admission cutoff and separate outcome wait. Retain effect
  gates and permits until actual cleanup, including after uncertain outcomes.
- Separate four control connections from eight effect connections. Acquire
  bounded ordinary and urgent permits before checkout and reserve source and
  closure resources before admission.
- Close source admission, freeze one bounded immutable input, verify outside SQL
  locks and promote one content-addressed manifest. Polling reads persisted
  progress; it does not start a new verifier.
- Use independent Handheld stream owners and immutable batches. Persist ACK
  witnesses before reclaiming covered files, retain partially covered batches
  and drive uploads through bounded, coalesced wakes.
- Keep browser capture within its 30-buffer pool. Cap waveform credit at the
  writer's pending limits, drain at zero credit and retire a refused binding
  before replaying retained data.

### Clinical review and optional media

- Preserve atomic native decisions, observations and delivery intents. Pin
  external effects independently so mapping or network failure cannot undo
  valid native acceptance.
- Index disposable monitoring by exact source identity, separate feed and
  signaling pools, bound request deadlines and retain uncertain capacity until
  cleanup. Preview uses Opus 0.4.0 and RTC 0.3.1, including independent RTC
  authority leases and packet freshness.

### Release verification

- Update browser asset hashes, shared vectors, package composition, examples
  and fault/soak oracles for the current contracts. Remove production fault
  selectors; identify instrumented fault builds separately from unchanged
  installed-candidate tests and clean soaks.
- Require genuine Mix/Weld output, exact archive/registry proof and review of
  candidate lock changes. The soak wrapper no longer commits source changes.

Mandatory software, installed-artifact and native qualification remain required;
physical durability and clinical readiness require separate evidence. Publication
is a separate authorized step.

## 0.3.1 — 2026-11-26

- Preserve fresh monitor audio across gap-only batches and distinguish ineligible clinical measurements in Exam.
- Use MedEx receipt progression in Exam and Handheld, retire ingress after a failed database transaction, and report FHIR mapping failures separately from clinical eligibility.
- Isolate local monitor processing from authoritative paired capture. Durable spool batches, upload and operator stop continue through a stalled or failed monitor.

## 0.3.0 — 2026-11-25

- Reject empty Preview credentials and out-of-range environment listener ports;
  document host-owned runtime configuration for Preview Hex consumers.
- Include frozen C sources, Makefiles, explicit Opus archive bytes, and native
  cache selection in source build identity so stale native artifacts are not reused.
  Require an absolute `MED_EX_OPUS_TARBALL` path so consumer and provider builds
  identify the same offline archive, preserving symlink traversal in that path.
- Keep native qualification on locked Hex packages unless `--med-ex-project`
  explicitly selects a candidate; ignore stale staging pointers by default.
- Repair the failure-matrix citation guard and add direct regression cases.
  Register the hardening guides in workspace and projected Exam docs, correct
  their proof scope, and render Mermaid on each ExDoc page load with the current theme.
- Support file-based deployment configuration (`/etc/med_fabric/{exam,preview}.json`) across Exam and Preview.
- Consolidate media dependencies on `med_ex_opus ~> 0.2.0` (Port-isolated C11 `libopus` encoder) and remove the legacy Membrane `:ratio` Git override from Exam and combined Mix consumer guides.
- Add failure-matrix, operations/telemetry, security/clinical-boundary, and core-API/compatibility guides plus `ops/check_hardening.exs`.
- Align `mf_exam 0.2.0`, `mf_preview 0.2.0`, and `mf_handheld 0.2.0` on `med_ex ~> 0.3.0`, `med_ex_opus ~> 0.2.0`, `med_ex_rtc ~> 0.2.0`, and Weld `0.19.0`.

## 0.2.0 — 2026-11-25

- Add a Weld maintainer project and a release manifest for the standalone
  Exam package, including its internal applications, static files, and SQL migrations.

- Centralize transport membership checks and pass explicit workflow resources
  through recording and review services, including isolated integration tests.
- Reuse the SDK's WAV validation and preview clock rules; retain full-file
  integrity verification and same-descriptor range streaming.
- Keep recovered file identity separate from the reservation-backed continuity
  assertion in the recording coordinator.
- Run combined candidate QC against the exact prepared SDK release project and
  verify its packaged browser assets.
- Reserve acquisitions before PCM, recover finalized evidence after interruption, and serve verified, seekable recordings with bounded memory.
- Support encounter-scoped FHIR bindings, strict observation confirmation, distinct input devices, authenticated HTTPS ingress and TURN credentials.
- Verify segment occurrences and contiguous review ranges before committing clinical
  decisions, and preserve durable receipt identity when capture reaches capacity.
- Handle multi-sequence replay gaps and retire Preview peers on encoder failure.
- Enable host-fenced 15-frame pipelined batching with O(k) Handheld spool reclamation and verified 29-minute ext4 capture, finalization, and review.
- Allow one active acquisition per encounter and profile, admit supported nonzero source epochs, and derive synthetic clock validity from probes. Use the SDK interlock for Handheld command decisions and check the synthetic PLXS mapping against SDK serialization.
- Qualify Exam, Handheld and Preview 0.1.1 against MedEx 0.2.1. The release guide
  describes artifact preparation, qualification and publication.


## 0.1.0

- Compose two-way WebRTC talkback, independent diagnostic preview and recording, and manual pulse review in one exam.
- Commit clinical acceptance and its FHIR outbox intent atomically in PostgreSQL.
- Verify the Mix release with Chromium and native PostgreSQL and HAPI.
