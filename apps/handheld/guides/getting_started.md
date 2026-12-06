# Getting started

Configure an installed `mf_handheld ~> 0.6.1` application against the matching
revision-3 Exam host. A development checkout selects MedEx through the repository's single
`.mix_sources.json` mechanism. Published package dependencies remain normal,
bounded Hex requirements.

Create a configuration file with provisioned paths and an enrolled identity:

```json
{
  "server": "wss://exam.example.test",
  "credential_file": "/etc/med_fabric/device-token",
  "ca_file": "/etc/med_fabric/exam-ca.pem",
  "device": "reference-device",
  "encounter": "encounter-1",
  "acquisition": "acquisition-1",
  "spool_root": "/var/lib/med_fabric/handheld",
  "seconds": 60,
  "seed": 7,
  "max_credit_frames": 32,
  "max_credit_bytes": 262144,
  "preview": false
}
```

The credential is a separate protected file, 16–4,096 bytes after trimming.
The endpoint must use WSS and its certificate must match the approved host.
Omitting `ca_file` uses the platform CA store; it does not disable verification.
Device, encounter and acquisition identifiers use bounded ASCII identifiers.
The host must have an active enrollment/grant for the source profile.

Invoke `MedFabric.Handheld.CLI.main/1` with `--config` and `--scenario paired_exam` or
`--scenario plx_spot_check`. The paired profile records separate audio and ECG
streams under one acquisition. PLX records discrete events and their final
inventory, without inventing waveform streams. Browser microphone production
belongs to Exam.

The first authenticated hello fixes descriptors and advertises API revision 3.
Every later connection receives a unique server-issued incarnation. An uploader
opens its own stream binding and receives a fully durable verified prefix.
Lease validity is measured from the start of the admission/heartbeat request;
delayed replies do not start a fresh local timer.

The reference oscillator reports observed synthetic packet coordinates, source
boot identity and declared timing uncertainty. Its calibration applies only to
the simulator. Keep source files and reports for the
exact native test run; `status: complete` in `result.json` requires a verified
sealed host manifest, whereas `interrupted` preserves retained local evidence.

Audio and ECG quotas are independent: 60 MiB / 90,000 retained records and
4 MiB / 10,000 respectively. The event-only queue has a 64 MiB / 100,000-record
bound. The source validates full maximum encoded records and batch headroom
before starting. Lower advertised byte credit must still fit a complete encoded frame and gap.
Preview off still runs mandatory device command persistence; it creates no
optional Monitor worker. Do not reuse a revision-2 spool root.

Optional `spool_limits` selects lower real per-queue byte quotas, for example
`{"audio":1100000,"ecg":4194304}`. Keys must belong to the chosen profile and
values must be positive integers no greater than the reference maximum. The
actual batch/event plus 1 MiB witness reserve must fit before admission to local
production. Small quotas shorten tolerated outages; they do not authorize lost
coverage. The old combined `spool_limit` option is refused.
