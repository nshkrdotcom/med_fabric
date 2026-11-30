# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0] - 2026-11-28

- Implement Fabric acquisition v3 and MedEx 0.5.0 integration with pure stage,
  one protected group, absolute admission/wait deadlines and durable-only ACKs.
- Reserve independent control/effect pools and root try permits, retain unknown
  cleanup occupancy, and enforce source/history/metadata/closure budgets.
- Replace staged-manifest finalization with one immutable frozen input, bounded
  verification workers, exact content-addressed install and single promotion.
- Replace current schema/root identity and recovery catalog with v3; delete
  transport observations, production Barrier selectors and obsolete recorder.
- Enforce 28-credit browser capture and zero-credit drains, finalization phases,
  truthful visibility/context stop, exact media slots and named bounded HTTP.
- Preserve native review/outbox semantics; update current tests/docs/assets and
  select release revision 0.4.0 with recomputed browser SHA-256 pins.

- Isolate each Preview signaling operation on a fresh bounded HTTP/1 connection
  rather than reuse a socket approaching the sidecar's idle timeout. Preserve
  no-retry semantics and the independent lossy feed pool.

All mandatory runtime/installed/native/soak gates must pass before publication.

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
