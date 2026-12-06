# Operations, restoration and telemetry

Operate one authoritative Exam capture service per database/evidence namespace,
with exclusive ownership of a trusted local root. Bind an immutable deployment UUID to both DB
identity and root marker. Root-lock loss stops writable service activity; restart
requires confirmed old-service/storage-worker/OS quiescence. No simultaneous
writable clones, shared-filesystem failover or automatic root reacquisition.

The schema bootstraps only empty or exactly current revision-3 state under an
advisory lock. Startup refuses partial or unsupported schemas without resetting them. SQL and browser
assets resolve from the installed mf_exam application, not checkout paths.
Validate required production runtime settings, TLS/CA, pool bounds, secrets and
filesystem ownership before listener activation. Optional Preview may be absent;
an explicitly invalid configuration is an error, never insecure fallback.

Before taking a backup, establish coordinated quiescence and inventory the
database cut point, deployment UUID, journal/index/manifest hashes, device
spool and ACK coverage, and unresolved pinned delivery attempts. An older internally consistent snapshot can omit later
irreversible actions. Use trusted later evidence/WAL/attempt records and remote
identity reconciliation to account for them. Never invent a missing decision or
new external ID. Quarantine affected scope and block writes/dispatch if accounting
is incomplete; block the entire namespace if scope cannot be bounded.

`MedFabric.Store.Recovery.block(db, cut_point)` explicitly blocks the namespace
using the retained PostgreSQL WAL LSN. Normal application startup refuses a
blocked deployment. Recovery runs through a separately constructed, non-listening
`MedFabric.Exam.Context` with the same explicit database, trusted artifact root,
exclusive root owner and writer registry. Establish actual service/storage and
delivery-sender quiescence first; a database flag is not proof of it.

`MedFabric.Exam.AcquisitionRecovery.inventory(context)` acquires the common
stream effect gates, checks every declared journal and installed manifest against
the blocked SQL catalog, and returns canonical inventory bytes, digest and cut
point. Preserve those exact bytes with the corresponding authoritative DB/WAL
and spool inventory. `AcquisitionRecovery.reconcile(context, bytes, digest)`
re-reads actual SDK recovery proofs under those gates and permits continuation
only when deployment identity, schema, cut point, native catalog, attempt
history, journals and manifests agree. Unknown artifact directories, missing
later facts or conflicting prefixes refuse recovery. An operator assertion that no later effects exist cannot replace this
inventory. Reconciliation cannot reconstruct missing decisions from remote
FHIR resources.

## Telemetry and privacy

Record low-cardinality state codes, counts, latency, lag, drops and recovery metrics.
Keep logs private and bounded; no clinical payload, raw audio, SDP, token or
remote body. Observe pending frames/bytes, spool peak, mailbox/queue peaks,
checkpoint/ACK latency, recovery time, native process cleanup and actual reclaim
work. Keep source identity and exact archive checksums in qualification evidence.

Exam and Preview default to Logger `:info`; the Exam test configuration retains
its warning threshold. Installed executable consumers must import the package
configuration or set the same defaults themselves. Phoenix filters credentials,
session/lease/creation tokens and clinical/media fields. Store does not install a
query logger callback. Host-owned primary filters redact messages and arbitrary
metadata from the database, HTTP and media dependency namespaces, retaining the
original severity, a fixed category and a safe originating MFA when available.
They also redact OTP crash reports identified with those dependencies or clinical
host/SDK processes; unrelated OTP reports and fixed host diagnostics remain
visible. Installation is idempotent across host restarts. The filters remain
installed for shutdown reporting for the lifetime of that VM.
Runtime configuration is evaluated before these filters exist; malformed Exam
configuration therefore raises fixed categories without echoing JSON fragments,
credential paths, encounter bodies or invalid URL values. Delayed OTP crash
reports retain their ownership classification through the standard own-process
and neighbour report fields even after the originating PID exits.

The pinned `ex_webrtc 0.18.0` source includes warning paths that inspect transport
exit reasons and RTCP packets; an info threshold alone therefore cannot implement
this policy. See its [PeerConnection source](https://hex.pm/packages/ex_webrtc/0.18.0/files/lib/ex_webrtc/peer_connection.ex)
and the documented [Logger primary filter API](https://hexdocs.pm/logger/Logger.html#module-filtering).
This is a bounded policy for known Logger/OTP paths, not a guarantee about arbitrary
third-party direct stdout/stderr writes or newly introduced namespaces. Run the
secret-sentinel startup, SQL-fault and native failed-negotiation regressions in
the actual source and installed executable hosts before qualification.

## Worker failure and delivery recovery

Finalizer, expiry and delivery workers and the optional Preview supervisor are siblings in
a one-for-one background supervisor after Endpoint. A child fault leaves the
other workers and admitted capture intact. Repeated fatal failures can still
exhaust OTP restart intensity; predictable database/poll/item failures use fixed
diagnostics and a bounded next poll. A failed delivery item defers its due time by
five seconds without consuming an execution, changing its disposition or clearing
a lease. Core database/schema/root/recovery failures retain the outer rest-for-one
fence and restart dependent acquisition and Endpoint.

An expired exact claim with only an immutable `claim/admitted` record can settle
as `noncommitted/expired_before_send`; the token is fenced in the same transaction.
Any committed send marker stays `unknown/claim_expired`, since an already admitted
HTTP effect can arrive late. Earlier uncertain attempts still constrain retry and
confirmation. Missing, mismatched or terminal current-claim history returns
`invalid_claim_history`; the expired token remains unusable and no historical
repair is made. This is a release-blocking corruption condition requiring a
separately authorized reconciliation plan, not permission to backfill old data.

## Filesystem ownership

Effective UID checks read the effective field of Linux `/proc/self/status` or use
a bounded, trusted absolute POSIX `id -u` executable when procfs is unavailable.
Identity resolution uses no VM-global cache. Every existing ownership boundary
retains fresh path, UID, lock and retirement validation; root owners additionally
pin device/inode identity so same-UID directory replacement cannot inherit a
held lock. Handheld rechecks its owned root before spool operations. Root lock
and flock requirements, unsupported platforms, and the ext4 qualification target
remain explicit; this UID fallback alone does not make those facilities portable.
Measure commit/recovery and full clean-soak performance on the final closure;
source changes alone do not establish performance improvements.

See the [coordinated release guide](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/releasing_exam.md) for approval and preservation prerequisites. No automatic
evidence deletion or destructive downgrade is permitted.

## Watching a candidate soak

From the Fabric root, run `./ops/soak.sh`. At startup it prints one
`tail -F` command for candidate preparation, capture and verification. During
capture, `soak-samples.jsonl` records audio and ECG progress, lag, host pressure
and database activity every five seconds. Each mode writes its verdict and
sampled timing summaries to `native.json`. For the inputs, explicit lock review
and release gate selection, see the [coordinated release guide](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/releasing_exam.md).

## Capture revision 4, cleanup and operation timings

Use `deployment-v4.json` and `acquisitions-v4` for capture while preserving the
unchanged `001_schema_v3.sql`, acquisition-v3 wire, receipt-v3 vectors and
source-spool-v3 schema. Native `.mec4` chunks carry canonical MEH4/MEC4 preambles
and records. Indexes and manifests use revision-4 schemas. Earlier capture roots
are rejected; their bytes must remain outside the writable namespace.

Startup first verifies the deployment/DB/root inventory and actual attempt
prefixes. Only then does the existing root owner enable automatic maintenance.
The exclusive maintenance claim excludes capture, playback and verification;
all scanning and deletion occurs outside the root GenServer. A pass is limited
to 30 seconds and 64 known abandoned attempts, and is scheduled no more often
than once per 30 seconds. Uncertain cleanup retains the claim until controlled
restart and reconciliation. A known unaccounted namespace preserves every file.

The explicit pin set includes active writers and readers, every non-null SQL
receipt (even a disconnected stream), every sealed index and reachable
predecessor, frozen inputs, promoted manifests and all uncertain writes. Newer
files beside an older SQL snapshot never become deletion candidates. After
proved quiescent receiptless preparation cleanup, directory sync and allocation
epoch advancement make the next resource reservation remeasure actual usage.

Production `[:mf_exam, :acquisition_ingress, :operation]` events report
`start_us` and `duration_us`, stage, operation class, outcome and opaque
`operation_id`, `connection_id`, `attempt_id`. Stages include authorization,
submission, physical_commit, projection, retirement, prefix_confirmation,
successor_open and first_durable. The last measures local open start through
the first projected durable group; Handheld's receive observation supplies the
actual end-to-end ACK latency. Existing checkpoint/writer_checkpoint events
remain. Capture both distributions and maxima by stream and phase. Collector
identifiers are correlation hashes, not acquisition/actor/source data, and
telemetry never serializes waveform bytes, descriptors, leases or receipts.

### Destination audit settlement (D4)

The optional `destination_audit_file` in Exam configuration names an
 administrator-managed JSON file with `operators` (approved actor IDs) and
`authorities` (exact pinned HTTPS destination URL -> `{public_key,
qualification_ref}`). `public_key` is the canonical base64 encoding of a raw
32-byte Ed25519 public key. No trust anchors or qualification identifiers are
accepted from a browser. Provision an anchor only after independently qualifying
that destination's authoritative audit process for exact dispatch resolution,
resource identity/content, uniqueness and exclusion of a late effect. A signature
alone does not qualify a remote audit process. Default is no verifier, GET-only
reconciliation of unknown effects.

An authenticated encounter clinician who is also an approved operator may POST
to `/encounters/:encounter_id/observations/:id/settle-delivery` with normal
session/CSRF protection, `attempt_id` and `evidence` containing canonical base64
`statement` and `signature`. The signed message is the ASCII domain prefix
`medfabric.destination-audit.v1\n` (actual newline) followed by exact canonical
MEJ1 bytes. Statement fields are the exact delivery, destination, observation,
identifier system/value, pinned fingerprint, attempt, original token, result and
history ordinals, `audit_ref`, `qualification_ref`, `format`, `outcome`,
`remote_ref`, `finality`, and `remote_count` defined in `DestinationAudit`.
A unique matched effect requires `committed_no_late_effect` and count 1;
noncommit requires `noncommit_final`, count 0 and null remote reference.
An ordinary GET, a missing resource, or a verified flag is insufficient.
Store rechecks all original attempt/history bindings under its existing locks;
repeat the exact evidence after an unknown response, never issue a new POST
just to resolve uncertainty. Do not log or retain the submitted clinical receipt
in the browser; the immutable SQL history retains bounded audit reference and
proof digest. This signed adapter is not destination qualification evidence.
