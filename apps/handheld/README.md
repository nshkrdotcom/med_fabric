<p align="center">
  <img src="https://raw.githubusercontent.com/nshkrdotcom/med_fabric/main/apps/handheld/assets/handheld.svg" alt="Med Fabric Handheld logo" width="200" />
</p>

# Med Fabric Handheld

<p align="center">
  <a href="https://github.com/nshkrdotcom/med_fabric/tree/main/apps/handheld"><img src="https://img.shields.io/badge/GitHub-mf__handheld-345366" alt="GitHub source" /></a>
  <a href="https://github.com/nshkrdotcom/med_fabric/blob/main/apps/handheld/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
  <a href="https://hex.pm/packages/mf_handheld"><img src="https://img.shields.io/hexpm/v/mf_handheld" alt="mf_handheld Hex version" /></a>
  <a href="https://hexdocs.pm/mf_handheld/"><img src="https://img.shields.io/badge/HexDocs-documentation-blue" alt="mf_handheld HexDocs documentation" /></a>
</p>

> **Release note.** `mf_handheld` 0.6.1 pairs the revision-3 spool, custody,
> receipt, and upload contracts with MedEx 0.7.1. These core interfaces are
> settling, though targeted refinements may still occur as operational
> experience grows.

`mf_handheld` 0.6.1 is a reference device application that records source data
in immutable local queues and uploads it to Exam over authenticated TLS. Build
it directly with Mix; its runtime dependencies are `med_ex ~> 0.7.1` and Gun.
The paired acoustic/ECG and PLX spot-check fixtures exercise software behavior,
not physical-device calibration or clinical readiness.

## Ownership

`Session` coordinates source admission, control and bounded reconnect. One
session root holds the exclusive OS `flock` through an independent custodian;
one temporary `Spool` process owns
each active audio, ECG or event queue. Independent producers and uploaders do
not wait on another stream's queue owner. Root metadata writes use the root
mailbox. Explicit callback retirement permits recovery; unproved root or queue
death fails the writable VM closed before a successor is admitted.

`DeviceControl` is mandatory for the paired profile. It owns one command slot
and the durable 4,096-entry exact result/readback ledger. `Monitor` is a separate,
optional latest-batch rendition worker, allocated only when preview is enabled.
Neither viewer availability nor native media can gate raw capture or command
persistence. This package installs no Opus, RTC, database or clinical authority.

## Run

```elixir
{:mf_handheld, "~> 0.6.1"}
```

```sh
mix run -e 'MedFabric.Handheld.CLI.main(System.argv())' -- \
  --config /etc/med_fabric/handheld.json --scenario paired_exam
```

The other scenario is `plx_spot_check`. Configure an approved `wss://` endpoint,
protected credential/CA files, enrolled source identity, and an absolute fresh
spool root. TLS certificate and hostname verification remain enabled. Actual
hello, descriptor, open, frame, gap and event sizes are checked before source
production. The host must accept API revision 3 and
`medfabric.acquisition.v3`; no old dialect or namespace is converted.

## Durable source boundary

Reference audio commits five 20 ms frames in one immutable `MBQ1` file. ECG
commits one 100 ms frame per file. A gap occupies its own batch. The complete
batch is validated, written, synchronized and exclusively installed before the
local cursor advances. A producer offers only metadata to `DeviceControl`
immediately afterward, then optionally offers a disposable monitor batch.

Handheld advertises up to 32 operations and 262,144 encoded bytes. Exam caps
the opened waveform stream at 16 operations and honors lower negotiated limits.
The uploader holds one verified disk batch and a bounded ordered operation ledger. One coalesced spool wake drives progress. Immediately after a
frame exhausts either credit dimension, or when the next known record cannot
fit, it sends one independent explicit drain and waits for that exact response.
The host owns nominal group checkpoint timing; the source does not poll it.

Only an authenticated, binding-matched nine-field `Receipt` establishes the
remote durable prefix for the source. The spool
verifies retained coverage and the complete relevant batches, synchronizes the
new `ack.json` witness, and then reclaims wholly covered batches. A partial ACK
never rewrites or deletes an uncovered batch suffix. Fresh admission refusal
retires the entire binding and retains every uncovered byte for reconciliation.

Waveform source stop drains the actual local tail, obtains `stream_closed`, then requests
`finish_acquisition`. `settlement_pending` and `finalizing` are polled at least
one second apart with the same operation identity. Frozen status polling does
not renew capture. Only `sealed` with a manifest digest and disposition establishes acquisition
completion; verification/integrity blocks remain explicit failures.

PLX is event-only: event acknowledgments bind exact event IDs and fingerprints,
not waveform receipts. Before deleting event bodies, synchronize the complete
authenticated final inventory and verify surviving records against it.

## Guides and verification

- [Getting started](https://github.com/nshkrdotcom/med_fabric/blob/main/apps/handheld/guides/getting_started.md): source configuration and admission.
- [Spool and recovery](guides/spool_and_recovery.md): binary batch format, P/L/D,
  receipt persistence, command boundaries and event semantics.
- [Deployment](guides/deployment.md): process/filesystem ownership and release gates.

Run format, compile with warnings as errors, ExUnit and ExDoc with the pinned
Elixir/OTP toolchain. Detached tests take `MEDEX_RECEIPT_VECTORS` and
`FABRIC_WIRE_VECTORS`; each test checks its pinned SHA-256. TLS/Exam/PostgreSQL,
actual ENOSPC/crash recovery, native media and 1,740-second ext4 qualification
are separate gates. Missing prerequisites are **NOT RUN**, never inferred from
unit results.

**License:** [MIT](LICENSE).
