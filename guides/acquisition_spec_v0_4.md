# Current acquisition contract — Med Fabric 0.5.0

This specification defines Fabric's acquisition, persistence and authorization
contract for SDK API revision 3 and `medfabric.acquisition.v3`. It is intended
for host and device implementers. Qualification claims require actual reports;
this contract does not establish physical durability, OEM-device fidelity or
clinical readiness.

## 1. Scope and composition

[MedEx](https://github.com/nshkrdotcom/med_ex) 0.6.0 is a domain-independent
technical SDK. It owns typed stream,
frame, measurement, status, clock, receipt, credit and storage contracts. It does
not own Fabric RPC, clinical evidence policy, authentication, source cadence or
browser assets. Its pure Core and effectful Capture components become one public
`:med_ex` application through the existing Weld composition.

Fabric is a single writable POSIX reference host. Exam 0.5.0 composes private
Domain, Store and Interop with Phoenix/LiveView. Handheld 0.5.0 is a direct Mix
source application. Preview 0.5.0 is an optional separate BEAM using independent
Opus 0.4.0 and RTC 0.3.2. Recording and review do not require Preview.
The Fabric root coordinates source projects through Blitz. Weld constructs only
MedEx and Exam; the four other release packages use direct Mix builds. The
supported deployment has no distributed storage service or migration layer.

The SDK can be embedded independently for local capture or event-only use; its
Opus and RTC providers are also independent. Fabric compositions are Exam with
its browser, Exam with Handheld, and Exam with a separately authorized Preview.
Native clinical review and delivery remain independent of media.

## 2. Values and persisted identities

The exact nine-field Receipt is:

| Identity fields | Durable position fields |
|---|---|
| stream_id, source_epoch, descriptor_ref, fence, journal_id | journal_generation, journal_digest, durable_sequence, durable_sample |

Canonical integer values are decimal strings in persisted JSON. Unknown semantic
values and actual text are distinct. Typed parsers require exact nested keys,
validate descriptor digests and bind frame/segment/gap/predecessor values to the
same stream. General current-contract integers are bounded uint64; Fabric's SQL
composition additionally refuses values its signed database representation cannot
store. Rational clock fitting uses at most 64 probes and bounded arithmetic.

MEX1 retains its 48-byte binary frame header. Physical revision-4 storage uses
MEH4 chunk preambles and MEC4 authenticated records with inline native payloads.
The journal language is `medex.journal.v4`; stream index and Fabric manifest
schemas are revision 4. Receipt, SQL, wire and spool identities stay revision 3.
Only current values are parsed. Wrong schemas are ordinary validation errors, not negotiation.
The SDK's current format guide specifies byte domains and shared golden vectors.

Fresh Fabric roots contain `deployment-v4.json` and
`acquisitions-v4/<sha256-acquisition-id>/<stream>/<fence>/...`. Manifests are
`<sha256-bytes>.manifest.mej1` under the acquisition directory. Visibility derives
from the exact promoted SQL digest, never directory order or a mutable filename.
The SQL baseline is `core/store/priv/sql/001_schema_v3.sql`. Startup requires
matching deployment identity, a trusted exclusively owned root and an explainable
catalog. Existing data are preserved; no automatic reset or earlier reader exists.

## 3. Stage, authorize, commit and acknowledge

`StreamWriter.push/4` and `record_gap/4` stage one bounded group in memory.
`Staged` exposes accepted sequence/sample, pending operation/native/encoded byte
counts, pressure, oldest pending monotonic time and fresh/pending/committed
duplicate classification. Staging, refusal, duplicate/conflict detection, reads,
discard and owner death do not flush or quarantine evidence. A staged value is
never a durability receipt and does not release source credit.

The SDK has no autonomous timer. The owner applies pure `CheckpointSchedule`:
arm once from the first pending operation, checkpoint on pressure or explicit
drain, invalidate old tokens after checkpoint/discard, and have no timer when
idle. Pressure conservatively includes the next legal same-profile frame,
updated segment fields, metadata and separators. The owner commits before
dequeuing a pipelined suffix that no longer fits. Empty checkpoint is a no-op.
A gap occupies its own group and credit slot, including sample-only gaps at the
same sequence coordinate.

Exam holds one root-owned stream gate through the effect lifecycle. Fresh stage
and stage responses use no SQL. The owner authorizes one immutable group in a
short transaction that ends before any physical effect. A monotonic anchor is
taken before the database query;
remaining grant duration is measured using the database clock after required
locks. The cutoff is the minimum of that original anchor plus remaining duration,
the original anchor plus admission budget, and any earlier bound. Query/checkout
latency consumes this budget. No later duration addition extends it.

The writer independently checks actual admission before `admit_by`. Once admitted,
filesystem work can settle after that cutoff; `wait_until` is a separate absolute
outcome deadline. A bounded transaction-free effect-pool probe immediately before submission
establishes backend responsiveness. Known backend loss forbids submission. A
racing unknown outcome preserves the gate and cannot authorize another group.
Revoke prevents new authorization; the single group already authorized can enter
before its original cutoff and settle. This is not an atomic network revoke.

On barrier success, a second short transaction projects the exact durable
receipt. It locks acquisition UPDATE, session SHARE and then exact attempt
UPDATE, never the reverse order. Authority authorization uses SHARE locks on
encounter, acquisition, session and source rows before attempt UPDATE. Heartbeat
uses the distinct session NO KEY UPDATE mode and never upgrades the acquisition
lock. The host checks current authority and connection incarnation immediately
before replying. Receipt history remains evidence but
does not renew a lease. Unknown SQL or filesystem outcomes suppress a durable
ACK, retire the writer, prove actual OS/resource quiescence and reconcile the
surviving prefix. No caller kills a writer to pretend a synchronous I/O stopped.
A successor always has a distinct fence and imports the exact confirmed prefix.

`Storage.File.prepare_successor/2` runs outside SQL and creates a bounded empty
target without copying or hardlinking historical payload. Its exact predecessor
reference binds fence, journal ID, chunk ordinal, record end offset and receipt.
A root-bound verified prefix from actual writer retirement permits warm
confirmation without historical payload reads or syncs when all pinned file
stamps remain unchanged. Missing proof, restart or mutation requires cold
verification. No confirmation invents visibility: only the admitted identity
record can publish the successor receipt. An unpublished preparation never
provides evidence or source credit.

## 4. Reserved database and root resources

Exam runs four control connections and eight effect connections on the existing
Postgrex driver. Slow storage effects cannot consume the control pool. Before
control checkout, the root owner grants try-only permits: at most one ordinary
and one urgent permit per acquisition, two ordinary permits across the root,
and three total. There is no waiter queue. Same-row database locks still apply;
a stop/revoke attempt can time out and must report that outcome accurately.

Permit occupancy outlives a timed-out or dead caller until actual transaction and
connection cleanup. Losing an owner does not create a free replacement slot.
Root memory/disk/entry admission bounds cover simultaneously retained writer and
verification state; their numeric safety is subject to measured reference-load
qualification. Optional media authorization uses a bounded nonqueueing effect
checkout and cannot borrow reserved control capacity.

## 5. Wire credit and control cadence

The sole wire specification is `apps/exam/test/fixtures/acquisition_v3.json`, with shared
role/vector fixtures and small directional codecs in Exam and Handheld. Browser
JavaScript tests use the same fixture corpus. No full SDK RPC implementation is
copied into each role.

| Dimension | Reference policy |
|---|---|
| Source batching | nominal 100 ms |
| Oldest pending remote checkpoint | 250 ms, earlier on capacity |
| Handheld hello credit ceiling | 32 operations and 262,144 encoded bytes |
| Browser transfer pool / hello credit ceiling | 30 buffers / 28 operations |
| Open waveform stream credit ceiling | 16 operations and 262,144 encoded bytes, or lower negotiated limits |
| Reference SDK checkpoint group | 16 frames, 262,144 native bytes |
| SDK maximum supported group | 64 frames |
| Exam writer frame payload ceiling | 1,920 native bytes for audio, 50 for ECG |
| Browser control envelope | independent negotiated WebSocket control budget |
| Device control cycle | nominal 100 ms; probe every fifth completed cycle |
| Source grant | renewable 30 s; stop at conservative local expiry |
| Produced witness P | nominal 1 s |

The protocol has no accepted-progress reply. A source retains exact operations until an
authenticated current-binding durable receipt covers their contiguous prefix.
Timer ACKs and committed-duplicate ACKs can be unsolicited; correlated drains
carry their exact operation identity. Terminal replies are `stream_closed`, with
zero writable credit and exact terminal/receipt identity. `Closed` does not mean
independently verified.

At zero slot or byte credit, send one explicit drain even if no next producer
record exists. Also drain when a known next record cannot fit either dimension.
Control/drain budget is independent of waveform credit. An exceptional fresh
refusal invalidates the whole binding, retains the suffix and reconnects from
confirmed D. There is no in-band suffix-refund protocol. Stale binding responses,
malformed receipt progression and mismatched handoffs are rejected.

Browser state is volatile and bounded. Tail/drain waits use the existing fixed
transfer buffers. Hidden-page or suspended audio context ends capture truthfully;
reload/page death does not claim offline continuity. Finalization polling stops
capture heartbeat/lease renewal and does not restart verification.

## 6. Handheld persistence and independent control

Each waveform has its own spool owner, source producer and uploader. Durable
storage is immutable per-stream MBQ1 batch files, with aggregate coordinates,
record lengths and hashes. A batch is all-or-none after file/directory barriers.
State retains bounded metadata, not the recording payload heap. Actual bytes are
verified before upload. A slow ECG owner does not serialize audio through one
shared queue process; physical storage contention remains measurable.

Let P be the produced witness, L the proven local tail, D the authenticated remote
receipt and W the locally persisted ACK witness. They are separate facts. Persist
W before reclaiming only whole batches covered by it. A straddling batch remains
and yields only its unacknowledged suffix. Sample-only gaps and same-coordinate
journal advancement retain exact identity. Recovery never substitutes P for L or
D; P beyond L can establish known loss while an unobserved tail remains unknown.

New committed batches coalesce bounded upload wakes. Reconnect reads current
metadata and bytes, rather than building an unbounded mailbox/payload queue.
Quota exhaustion, expiry, corrupt batches and unknown installs stop admission
without destroying retained evidence.

DeviceControl is independent of optional Monitor. SDK `ControlInterlock` uses
the lookup-only `device_decide/4` API; the host exact-command ledger has 4,096
entries and permits exact cached replay at capacity. The separate request-side
unknown-outcome history remains bounded. Command state binds ID, fingerprint,
boot, epoch and readback. Monitor gain is a disposable rendition change, never a
source configuration or therapy command. Its committed boundary is metadata;
missed/pending media notifications can drop optional batches without delaying
source capture or inventing an applied outcome.

PLX keeps the exact native indication, typed scalar/sentinel values, provenance
and final event inventory without allocating a waveform writer. Exam persists
the declared inventory before replay and resumes it across reconnects until the
missing events arrive.

## 7. Aggregate budgets and legal closure

The SDK applies finite aggregate imported-history budgets: 1,000,000 frames,
512 MiB native bytes, 100,000 generations/spans, 256 MiB journal/index bounds,
predecessor depth 32 and canonical nesting 16. Array cardinality is bounded before
JSON allocation. Default duration is not a hidden 30-minute SDK limit. A host may
select a stricter finite policy; Fabric's reference acquisition has its own
30-minute maximum.

Before source-writable identity/staging, reserve at least five remaining aggregate
generations and a future successor link, plus required byte/index capacity. The
ordinary terminal and a terminal-only recovery successor must remain legal.
Terminal-only admission requires two remaining generations and never accepts
source frames/gaps. At exhausted reserve, preserve the prefix and report capacity
block. A synthetic interrupted index cannot replace an absent terminal record.

Fabric admits at most two streams, 33 attempts per stream, 4,096 event rows and
16,384 fact/command rows. Mutation accounting reserves 64 KiB and 16 closure rows.
The frozen canonical input is at most 16 MiB, each final stream index at most
16 MiB and the manifest at most 64 MiB. Charge bounded metadata during mutation;
freeze performs the final exact canonical size/count check atomically.

## 8. Finalization state and mutation boundary

`reserved` is pre-session. The runtime phases are:

| Phase | Evidence mutation and visible result |
|---|---|
| capturing | Current authorized source operations and bounded facts |
| settlement_pending | Source admission closed; settle historically admitted effects and legal terminal/no-evidence disposition |
| finalizing | One immutable frozen input exists; verification and content-addressed installation outside long SQL locks |
| sealed | One exact verified manifest is promoted and visible for review |
| verification_blocked | Preserve the same snapshot; explicit retry of that snapshot only |
| integrity_blocked | Preserve actual evidence; no manufactured completion or admission |

The snapshot is absent in capturing/settlement_pending, required in
finalizing/verification_blocked/sealed, and may be present in integrity_blocked
only if created earlier. Freeze and finalizing transition are one transaction.
Later events, probes, receipts, source attempts, descriptors, inventories and
command mutations cannot alter frozen evidence. Authority/review/delivery state
has its own explicitly checked operations.

A bounded scanner reconstructs work from the persisted phase and starts at most
the configured verification workers (default two, maximum eight). Polling reads
state without creating a job. Within a verification attempt, verify each
terminal stream once,
install its exact immutable index, build/install one content-addressed manifest,
and use one short exact-snapshot compare-and-promote. There is no persistent
candidate/staging table or repeated full verification inside the SQL transaction.
Automatic verification and known resource refusals share a persisted
two-attempt budget. Later retry is explicit and names the same frozen digest.
Before freeze, exhaustion produces `integrity_blocked` with
`settlement_resource_capacity`; after freeze it produces `verification_blocked`.
Unknown cleanup retains capacity and gates.

Recovery distinguishes terminal recorded/no index, unpromoted files bound to a
known frozen input, promoted exact identity, prepared unpublished attempts and
unexplained physical data. Known promoted mismatch or unexplained catalog effects
block writable service. Independent review still verifies required evidence.

## 9. Native clinical decisions and delivery

Domain owns pure native validity, eligibility and review plans. Store commits a
clinical decision, immutable native observations and delivery intents atomically.
Mapper availability, network state or FHIR destination does not undo valid native
acceptance. Exact authorized request replay remains idempotent, including after
encounter closure.

Interop maps already committed observations. The outbox pins identity,
representation and destination before dispatch; distinguish blocked, unresolved,
retryable, conflict and confirmed outcomes. A remote match while an unsafe sender
may remain active is not proof of no duplicate. Keep distinct safe-repeat and
safe-confirmation predicates and bounded readback/remediation. Independent
Domain/Store/Interop use is exercised by `examples/clinical_core` without Exam.

## 10. Optional media

Latest slots are indexed by exact source identity and fan out only to bounded
subscribers. Offers and wakes are coalesced. Recording does not synchronously
wait for optional Preview. Browser candidate offers cannot publish without a
current source/grant check. ECG uses its own exact bounded latest slots.

Opus owns one Port and one pending operation. Operation IDs are consecutive
uint64 integers starting at one; the provider retains only the last admitted ID
and pending operation. RTC 0.3.2 separates peer leases from packet freshness.
Monitor and Preview derive logical packet sequence and 48 kHz media time,
including dropped intervals.

Named Finch pools separate feed and signaling. Each signaling operation uses a
fresh HTTP/1 connection with retries disabled. Worker, connection and fanout
caps and try-only authorization bound admission. An absolute monotonic deadline
covers checkout, connect and slow response. A timeout message or owner DOWN does
not free uncertain OS/HTTP/native resources; capacity stays occupied or quarantined
until cleanup is proved. Capabilities bind source kind/profile, acquisition,
generation/epoch, descriptor, purpose, viewer and expiry. Expiry never renews from
media traffic. Direct talkback still depends on cooperating clients for actual
P2P teardown; signaling cannot recall emitted media.

## 11. Conformance and qualification

S1–S9 reconciliation includes typed semantic/byte round trips, standalone owner
lifecycle, independent current-format/WAV verification, bounded ordering model,
SQL/state/permit tests, shared wire/receipt vectors, batch/witness replay,
finalization corruption/fault cases, native provider/media bounds and exact
installed package closure. The model and Python reader are qualification tools.
They are not runtime architecture or historical data readers.

Use the [failure matrix](failure_matrix.md) and
[release guide](releasing_exam.md). Full qualification must preserve exact command,
exit, source/archive/hash and report identities. Tests requiring Elixir, real
services, pinned native codecs, TURN, browsers or physical fixtures must actually
run on that host before any corresponding pass claim. No missing mandatory gate
is silently waived.

## 12. Product boundary

The reference software keeps committed native evidence, exact known gaps and
unknown tails distinct. Revision 3 retains native source facts rather than first-admitted transport
digests and SQL insertion-time history. It does not preserve equivalent
network-forensics evidence. A deployment
that needs arrival audit must specify that distinct host requirement explicitly.

A 250 ms checkpoint target and a 2 s soak lag threshold are engineering settings,
not clinical loss limits. Physical power-loss, named-device calibration, deployment
security/privacy/retention, workflow safety and clinical validation need their
respective owners and actual evidence. There is no clinical reliance claim,
autonomous offline exam, writable failover or therapy/actuation guarantee.

## 13. Open ownership and automatic maintenance

The root `Gate` decision binds the incoming connection, generation, caller and
incumbent before marking retirement. A monitor is installed before waiting.
Normal owner DOWN can wake one bounded readmission attempt using the original
local open deadline; timeout or unknown work cannot reset that budget. Gate
recovery must prove SDK attempt-lock quiescence before the replacement submits.
Authorizations contain exact operation/receipt identity and an owner-bound
monotonic single-use sequence, consumed by the root immediately before SDK
admission. Old or concurrent opens cannot reactivate a retiring incarnation.

Handheld and Exam each derive local open deadlines from their own authority
and request budget. No duration field is added to `medfabric.acquisition.v3`,
and no monotonic timestamp crosses machines. A late open reply cannot activate
a spool attempt, persist an ACK witness or return source credit.

Automatic chunk maintenance runs at a bounded, quiescent boundary after startup
reconciliation, at most once per 30 seconds. The root excludes all writers,
playback and verification readers while the worker validates the SQL catalog
and namespace outside the GenServer. Every non-null durable SQL receipt and
sealed index pins its attempt, including disconnected streams; verified
predecessor chains, frozen inputs and promoted manifests add pins. Unknown or
unaccounted files, incomplete recovery and uncertain writes are retained.
A pass removes at most 64 positively quiescent, receiptless unpublished attempt
directories. Each unlink/rmdir is followed by directory synchronization; partial
cleanup is idempotent on reconciled restart. Completed clinical evidence is
never eligible. Metadata/envelope and raw-payload budgets remain distinct even
though their bytes occupy the same chunk files.
