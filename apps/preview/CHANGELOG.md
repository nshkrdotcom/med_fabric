# Changelog

## [0.6.1] - 2026-12-06

- Align package identity and ecosystem requirements for the coordinated release.
  No additional production behavior change is claimed for this package.
- Qualification of this candidate is pending; prior results do not qualify it.

## [0.6.0] - 2026-12-05

- Require `med_ex ~> 0.7.0`; retain `med_ex_opus ~> 0.4.0` and
  `med_ex_rtc ~> 0.3.2`.
- Remove growing per-entry media quarantine and fail-stop the disposable
  Preview OS domain on active-media owner death, `Feed` crash with active
  peers, or unproved native teardown.

## [0.5.0] - 2026-12-03

- Require MedEx ~> 0.6.0 and RTC ~> 0.3.2; retain Opus ~> 0.4.0.
- Allow 8-second explicit close and 9-second child shutdown; prove RTC, encoder
  and Feed cleanup once before releasing capacity, retaining unknown quarantine.
- Refuse late negotiation answers and preserve original operation/grant cutoffs.
- Atomically own ticket publication and request slots, recover coalesced wakes
  and retain media quarantine until actual cleanup is proved.
- Add independent installed direct/relay browser media and deterministic race
  characterization. Native provenance and revised-source qualification remain
  release gates.

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0] - 2026-12-01

### Authority and lifecycle

- Select MedEx 0.5.0, Opus 0.4.0 and RTC 0.3.1. Renew RTC authority separately
  from per-packet freshness so a disposable media gap does not retire a valid
  leased peer. Silent peers still expire at their authority deadline.
- Bind capabilities to exact source kind/profile, generation, descriptor,
  purpose and expiry. Media remains separate from authoritative evidence.
- Replace media polling and full subscriber scans with exact source-indexed
  latest slots, bounded fanout and coalesced wakes.
- Bound request workers and retain uncertain HTTP, peer and native reservations
  until actual cleanup instead of recycling slots on timeout.
- Use current typed frame/uint64 parsing and consecutive Opus operation IDs.
  Retire old media resources and drain queued completions before restarting
  IDs in a new encoder.
- Preserve sanitized negotiation and peer failure causes and redact delayed OTP
  crash reports from owned or dependency processes.
- Read the listener port and credential file from deployment JSON. Remove
  their individual environment overrides and update isolation tests and
  deployment documentation.

## [0.3.0] - 2026-11-26

### Breaking changes

- Compose concrete Opus and RTC providers in a separate optional BEAM service.
  Remove base media facades, global selection and private handle matching.
- Bind viewers and feeds to source/generation/purpose with finite capacity and
  conservative monotonic authorization deadlines; retire stale resources.
- Compute emitted sequence and elapsed media tick from source coordinates,
  advancing sequence only after known successful submission.
- Preserve latest-only disposable frames and capture independence on all failures.
- Consume med_ex ~> 0.4.0 and providers ~> 0.3.0; publish directly with Mix
  without shipping `mix.lock` in the Hex tarball.

### Hardening

- Install host OTP log-privacy filtering aligned with `MedFabric.*` ownership,
  normalize expected startup failures and refresh third-party dependency floors
  (`bandit ~> 1.15`, `plug ~> 1.20.4`, `credo`, `dialyxir`, `ex_doc`).

### Tests and documentation

- Add capability, expiry, frame validation, log privacy, ownership and bounded
  peer tests.
- Exercise suspended-peer authority expiry with a shorter signed test lease,
  preserving real media and expiry assertions without changing production
  authorization deadlines.
- Document isolated runtime, direct/relay media and raw-integrity qualification;
  formal native and soak gates remain mandatory before publication.

## [0.2.1] - 2026-11-26

- Align release qualification and dependency floors with MedEx 0.3.1 and its 0.2.1 providers.

## [0.2.0] - 2026-11-25

- Reject empty shared credentials and invalid environment-configured listener ports.
- Correct native build prerequisites and document runtime configuration for host projects.
- Support file-based deployment configuration (`/etc/med_fabric/preview.json`).
- Adopt `med_ex_opus ~> 0.2.0` (Port-isolated C11 `libopus` encoder, removing Membrane/Ratio dependency conflicts), `med_ex_rtc ~> 0.2.0`, and `med_ex ~> 0.3.0`.

## [0.1.1] - 2026-11-25

- Close peers on encoder failure and preserve startup backpressure.
- Require MedEx 0.2.1.

All notable changes to `mf_preview` will be documented in this file.

## [0.1.0] - 2026-11-24

- Initial Hex release of the isolated Med Fabric Preview service (`mf_preview`).
- Loopback authenticated HTTP feed (`POST /feed`) with latest-only ETS buffering and 200 ms staleness guard.
- Signed short-lived viewer signaling (`offer`, `status`, `close`) backed by `med_ex_opus ~> 0.1.0` and `med_ex_rtc ~> 0.1.0`.
- Runs in a dedicated BEAM process isolated from Exam's database, enrollment keys, and authoritative clinical artifacts.

[0.3.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_preview-v0.2.1...mf_preview-v0.3.0
[0.2.1]: https://github.com/nshkrdotcom/med_fabric/compare/mf_preview-v0.2.0...mf_preview-v0.2.1
[0.2.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_preview-v0.1.1...mf_preview-v0.2.0
[0.1.1]: https://github.com/nshkrdotcom/med_fabric/compare/mf_preview-v0.1.0...mf_preview-v0.1.1
[0.1.0]: https://github.com/nshkrdotcom/med_fabric/releases/tag/mf_preview-v0.1.0

[0.4.0]: https://github.com/nshkrdotcom/med_fabric/compare/mf_preview-v0.3.0...mf_preview-v0.4.0
