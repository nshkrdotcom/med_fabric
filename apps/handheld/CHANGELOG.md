# Changelog

## [0.6.1] - 2026-12-06

- Align package identity and ecosystem requirements for the coordinated release.
  No additional production behavior change is claimed for this package.
- Qualification of this candidate is pending; prior results do not qualify it.

## [0.6.0] - 2026-12-05

- Require `med_ex ~> 0.7.0` and adopt shared `MedEx.Storage.RootLock` custody.
- Acquire exclusive spool `flock` and write canonical immutable `identity.json`
  (binding source descriptor/config fingerprint and boot) before network hello.
- Write separate immutable `source_started.json` (`origin_us` and producer
  witness) before producer dispatch; frozen-phase continuation never starts a
  producer, and config/integrity contradictions exit permanently with code `78`.

## [0.5.0] - 2026-12-03

- Require MedEx ~> 0.6.0, use shared strict effective UID, recording planning
  and bound frame validation; delete the duplicate local UID implementation.
- Preserve exact v3 spool, cursor, receipt, replay, device and event behavior.
- Add real physical ENOSPC and installed behavioral qualification entry points.
- Retain the OS lock in an independent custodian while root and queue writes
  retire. Require token-bound queue cleanup; unproved owner death fails the
  writable VM closed. Inherit the 35-second shutdown budget in Session.
- Route identity, inventory, command/result metadata and the bounded optional
  lab trace through the root owner. Keep waveform queues independent.
- Use one pure metadata policy for record/cache counts and bounded JSON reads;
  preserve legal large inventories and ledgers across restart and clean stale
  provisional staging files. Keep full-size stress tests separately selected.
- Release control tickets atomically across committed-boundary races and
  sanitize callback failures before OTP can log source or command data.
- Exit Session preflight/configuration failures with a sanitized shutdown
  reason instead of exposing raw exception input; retain resource cleanup.

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0] - 2026-12-01

### Breaking changes

- Require Fabric acquisition v3 and MedEx 0.5.0. Use exact connection bindings,
  nine-field durable receipts, terminal-recorded replies and asynchronous
  finalization. Provision a new revision-3 spool; earlier layouts are not read.
- Replace per-record waveform files with immutable MBQ1 batches. Verify full
  batch bytes, persist ACK witnesses before deleting covered files and keep
  partially covered batches for suffix replay.

### Source reliability

- Distinguish produced, locally durable and remotely acknowledged positions.
  Preserve retained evidence across loss of acknowledgments and uncertain
  installations; explicitly drain at zero credit even without a next frame.
- Give each stream its own owner and bounded wake-driven uploader, removing
  shared waveform serialization and retained payload history.
- Keep mandatory `DeviceControl` independent of optional `Monitor`. Use bounded
  exact cached-command lookup and preserve uncertain outcomes at committed
  boundaries rather than infer results from current settings.
- Reconcile a missed stream open using authenticated ancestor receipts and
  retained batch coverage before replacing the local ACK witness.
- Use the latest authenticated production deadline for capture reconnects and
  the session deadline for finalization-only recovery. Preserve interruption
  causes through transport, spool recovery and the CLI result.
- Update source quotas, replay/fault oracles and integration documentation.

## [0.3.0] - 2026-11-26

### Breaking changes

- Rename the module namespace from `MedExHandheld.*` to `MedFabric.Handheld.*`
  (with `MedFabric.Handheld.CLI.main/1` and `lib/mf_handheld/`) while preserving
  the `:mf_handheld` OTP application and revision-2 spool schema; no old-name
  aliases are retained.
- Adopt revision-2 control and typed SDK receipt semantics with authenticated
  connection incarnations, verified handoff and persist-before-delete coverage.
- Account for exact frame/gap operations and encoded bytes within negotiated
  credit; checkpoint the final short batch before waiting to seal.
- Preserve one durable spool, explicit reconnect/drain lifecycle and incremental
  reclamation; reject incompatible or corrupt persisted source state without
  mutating existing roots.
- Anchor fresh source clocks after admission/setup and reject started source
  markers whose persisted `identity.json` is missing or conflicting.
- Keep raw spool persistence ahead of disposable monitoring; bound command
  admission and poll-start validity and validate the complete persisted ledger.
- Consume med_ex ~> 0.4.0 through the single explicit development selector or
  normal Hex dependencies. Publish as a direct Mix package without shipping
  `mix.lock` in the Hex tarball; refresh third-party dev dependency floors.

### Hardening

- Synchronize graceful shutdown and failed initialization with the external
  spool lock holder; retain nonblocking refusal of competing owners and
  fail-closed behavior if ownership is lost.
- Add immediate supervised restart and failed-start ownership regressions.
- Require exact persisted acquisition identity fields; reject invalid identity
  contents and unsafe source markers before network admission or spool mutation.

### Tests and documentation

- Update receipt/reclaim, source-marker consistency, malformed state, startup
  privacy, asynchronous monitor and source tests.
- Document source continuity, retained evidence and native 29-minute qualification.

## [0.2.1] - 2026-11-26

- Keep distinct monitor batches captured in the same millisecond and preserve unread audio across gap-only batches.
- Use MedEx receipt progression before verifying local spool coverage and reclaiming records.
- Isolate local monitor processing from authoritative paired capture. Durable spool batches, upload and operator stop continue through a stalled or failed monitor.

## [0.2.0] - 2026-11-25

- Align base SDK requirement to `med_ex ~> 0.3.0`.

## [0.1.1] - 2026-11-25

- Replay multi-sequence gaps and stop production on verified premature terminal receipts.
- Own live per-stream watermarks in `Spool`, replace per-ACK directory scans with O(k) sequence-range reclamation, recover past reclaimed prefixes from validated persisted receipts, and negotiate up to 15-frame pipelined credit with single-credit fallback.
- Use MedEx.ControlInterlock.device_decide/3 for command replay and epoch decisions while bounding the persisted result cache. Check the synthetic PLXS adapter mapping with `MedEx.Serialization.measurement/1`.
- Keep staged waveform batches available to the spool after a caller timeout. Start capture and monitor workers only for paired exams.
- Require MedEx 0.2.1.

All notable changes to `mf_handheld` will be documented in this file.

## [0.1.0] - 2026-11-24

- Initial Hex release of the standalone Med Fabric Handheld client (`mf_handheld`).
- Synthetic RDP1 acoustic/ECG and PLXS pulse-oximetry peripheral drivers with local clock and command journal.
- Bounded disk spool with Linux `flock`/fsync durability and resumable Gun WSS/TLS transport against `mf_exam`.
- Consumes public `med_ex ~> 0.2.0` from Hex with standalone `mix.exs`, HexDocs guides, and Mix release support.

[0.3.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_handheld-v0.2.1...mf_handheld-v0.3.0
[0.2.1]: https://github.com/nshkrdotcom/med_fabric/compare/mf_handheld-v0.2.0...mf_handheld-v0.2.1
[0.2.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_handheld-v0.1.1...mf_handheld-v0.2.0
[0.1.1]: https://github.com/nshkrdotcom/med_fabric/compare/mf_handheld-v0.1.0...mf_handheld-v0.1.1
[0.1.0]: https://github.com/nshkrdotcom/med_fabric/releases/tag/mf_handheld-v0.1.0

[0.4.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_handheld-v0.3.0...mf_handheld-v0.4.0

## Historical 0.5.0 capture candidate notes (undated)

- Keep the acquisition v3 wire, MBQ1 spool and nine-field receipt unchanged.
- Bound connection, upgrade, open and reply acceptance by one Session-owned
  local monotonic cutoff. Reject late replies before watermark persistence.
- Return stream-open failures to Session for reconnect and remove worker-local
  retry loops; retain independent control and waveform transport roles.
