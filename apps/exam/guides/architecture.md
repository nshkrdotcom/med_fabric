# Exam architecture

Exam 0.6.1 coordinates acquisition v3, clinical authority, SQL and application
phases. Its Weld package combines private Domain, Store and Interop. MedEx
0.7.1 supplies the technical stream, receipt, writer, storage, clock and
verified-read contracts; Handheld and Preview are independent packages.

For the complete six-package dependency graph, runtime integration and
historical release views, see the repository
[architecture guide](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/architecture_and_roadmap.md).
This guide focuses on the installed Exam host.

## Effect admission

The root guard holds a trusted service UID/path/inode identity, immutable
`deployment-v4.json`, an exclusive OS lock and a fresh process incarnation.
An independent guardian owns the lock helper before admission and monitors the
root coordinator. Coordinator death cannot release the lock while detached
filesystem workers remain alive. The coordinator monitors the guardian in turn.
Both the lock file and marker are regular service-owned files with pinned inode
identity. Trust or lock loss stops the writable VM. Graceful shutdown waits for
actual proof callers and manifest installers to complete normally, then waits
for the lock helper's successful exit. Abnormal physical-owner death remains
fail-stop. A fresh startup must reacquire and reconcile the root.

A stream owner takes its root gate before any acquisition scope. MedEx `StreamWriter.push/4` and
`record_gap/4` validate and stage in memory, returning `Staged` without SQL
checkout or receipt publication. Exam's owner uses `CheckpointSchedule` to
target the oldest pending group's 250 ms deadline, checkpointing immediately
when pressure would make the next dequeue unsafe. The schedule itself performs
no I/O. Empty checkpoints return the existing durable receipt.

Each nonempty group enters the eight-connection effect pool. Its monotonic
admission start is captured before checkout and lock acquisition. Under the
locked current principal, encounter, grant/session, generation and lease, Exam
computes the one cutoff from the earliest remaining database authority and the
short admission budget. It passes that original `admit_by`, plus a separate
bounded `wait_until`, to the SDK. Authorization ends before a transaction-free
effect-pool responsiveness probe and before storage work. After a conclusive
physical result, a second short transaction locks acquisition, session and exact
attempt in canonical order and projects the receipt. No SQL lock spans open,
checkpoint, terminal or recovery I/O. Later groups require fresh authorization;
SQL rollback cannot undo physical journal progress.

Recovery retires actual writer ownership and takes the SDK attempt lock before
interpreting storage. A timed-out worker or dead coordinator does not prove
quiescence. Gates and reservations remain unavailable until actual recovery
proves cleanup. Even an unpublished attempt with no journal must acquire the
SDK recovery lock before being classified as inactive; its retained files are
charged to physical quota and are not source evidence.

## Reserved resources

The four-connection control pool is separate from the effect pool. Try-only
root permits are acquired before checkout: at most two ordinary scopes and
three total scopes, and at most one ordinary and one urgent scope for each
exact acquisition. Encounter-wide operations reserve the complete bounded set
and recheck it after the encounter lock. PostgreSQL lock waits are bounded.
Normal commit/rollback and check-in release permits; uncertain cleanup retains
them. Stop, expiry, closure and revocation use the urgent class.
Read-only browser session validation, acquisition page refresh, Preview signaling
and stream/monitor binding checks use the existing nonqueueing effect pool with
the short two-second transaction budget. They retain the same SQL authorization
and row locks; they do not compete for ordinary acquisition control permits.

Only one active acquisition is admitted at a root, with at most two native
writers. Finalization concurrency defaults to two, is configurable from one
to eight, and is limited to one while capture is active. Memory, allocated disk
blocks and directory entries are checked together with outstanding reservations.
Retained attempts and unknown files are never silently deleted for quota.
The default memory budget is 2 GiB; disk defaults to 16 GiB and four million
entries. The 512 MiB per-owner admission allowance is a conservative engineering
budget that must be measured in native qualification.
Configuration budgets are validated before root/lock effects; invalid budgets
are a known startup refusal and do not transfer ownership to the guardian.

## Persisted phases

| Phase | Allowed durable work |
| --- | --- |
| `capturing` | Authorized source events, controls and exact waveform groups |
| `settlement_pending` | Quiescence, recovery of already admitted effects, command closure, terminal settlement and the one freeze |
| `finalizing` | Verification attempt metadata and exact promotion; frozen evidence is immutable |
| `verification_blocked` | Read-only disclosure or an explicit retry of the same frozen digest |
| `integrity_blocked` | Read-only disclosure; pre-freeze historical recovery may still establish actual quiescence |
| `sealed` | Read-only evidence/status and separately authorized clinical review |

A reserved acquisition exists before source admission and is not a wire capture
phase. An expired reservation with no source evidence cannot invent a waveform.
Source hello and terminal status may rebind to a current authorized disclosure
session after capture has frozen; they do not renew the expired capture lease.

Finalization admission checks the exact waveform terminals or PLX inventory
before closing new source admission. Requested commands close as rejected; dispatched
commands without a proven outcome close as unknown. The finalizer settles old
effects, then stores exactly one canonical input of at most 16 MiB containing
frozen authority, source descriptors, attempt receipts, events, commands and
clock facts. Ordinary mutations reserve 64 KiB and 16 rows for closure.

A bounded worker reads that input once and verifies each terminal journal and
all referenced chunk ranges outside SQL. The SDK installs a canonical terminal
index. Exam builds and installs one canonical manifest of at most 64 MiB.
A single SQL compare-and-set checks the root incarnation, freeze identity and
digest, phase, exact terminal receipts and exact installed outputs, then writes
the final manifest reference and `sealed` phase. There is no candidate/staging
table and no durable transport observation table. Source polling never reruns verification. Confirmed ordinary resource refusals consume no deterministic repair budget.
Interrupted started runs back off for 15 then 60 seconds; the third parks
without changing phase or releasing the active profile. Authorized operator
rearm checks local root quiescence before locking SQL and requires exact phase
and absent frozen input or exact freeze identity and digest, resetting only the
interrupted counter so the scheduler arms the next run. Frozen deterministic
repair failures have a separate two-attempt budget; exhaustion becomes
`verification_blocked`, and retry must name the same frozen digest. Worker
retirement requires explicit local slot and gate proof; transient read or
resource failures reschedule without fabricating an integrity contradiction.
An absolute five-minute deadline quarantines a still running physical owner;
a late result cannot promote the blocked phase.
One finalizer coordinator scans durable due work at startup and once per second.
There is no separate wake table or additional scanner timer state; each worker
retains its own deadline and physical-retirement evidence.

## Clinical and optional work

Domain creates pure native review plans. Store locks exact evidence and commits
review, observations and pending delivery intents together. Interop maps only
committed observations; the outbox preserves exact destinations, resources,
external identifiers and attempt history across uncertain remote outcomes.

Live ECG is published only after authoritative commit to exact registered
source slots. Optional Preview has source-indexed latest slots, payload-free
coalesced wakes, fixed feed workers and separate signaling grants. Each
signaling operation uses a fresh HTTP/1 connection so that polling cannot
race idle keep-alive retirement; uncertain operations are never replayed. Feed
candidates older than 200 ms are dropped. An absolute watchdog stops the actual
HTTP owner; an unknown cleanup quarantines that slot. Linked request owners
cannot survive a Gateway restart and overlap replacement capacity.

The browser monitor owns one connection incarnation. Late configuration,
signaling, media and timer continuations cannot restore a destroyed incarnation
or close its replacement. Status and renewal schedule their next run only after
completion, so a stalled request cannot accumulate interval-driven work. Already
dispatched signaling remains ordered until completion or its bounded deadline;
local cancellation does not establish remote cleanup. The server's existing
quarantine and grant checks remain authoritative.

Talkback separately owns a current peer within each authorized call. Replacing
that peer revokes the old incarnation before closing it. Its late media events,
negotiation results and offer/answer signaling failures cannot retire the new
peer. Current-peer and call-authority failures still close the call and tracks.

Recovery uses the current SQL catalog and public SDK proofs under stream gates.
It refuses unexplained namespace entries and post-cutpoint effects. A valid
orphan manifest must match the one known frozen input and exact actual evidence;
it is never publication authority by itself. Restoring an older database cannot
erase later native, source or remote effects.

## Revision-4 storage and functional policies

The root shell retains one flock/guardian lifecycle and serialized monitors.
Pure `DeviceRootLock.Gate`, `.Ledger` and `.Control` implement ownership/retirement,
capacity and stale-measurement decisions, and ordinary/urgent permit policy.
Both writer and verifier reservations remeasure a stale root-token/ledger-epoch
snapshot at most twice; a capacity refusal never masquerades as that race.

Each admitted checkpoint appends native bytes and their authenticated metadata
to the current bounded `.mec4` chunk. Index segment ranges name fence, chunk,
offset and size. Verified playback resolves those ranges under the trusted
root and checks their exact digest before producing WAV or ECG views.
Successor attempts refer to the exact immutable predecessor record boundary.
Warm retirement shares its maintained verified prefix only within the same
root incarnation and unchanged chunk stamps. Cold startup verifies the complete
chain and exact known receipts before permitting admission.

Startup reconciliation enables bounded automatic maintenance. Active writers,
readers, every SQL receipt, sealed index, predecessor, frozen input and promoted
manifest are pins. Files absent from an older SQL snapshot remain investigation
evidence. Only known quiescent receiptless unpublished directories may be
removed; uncertainty retains the maintenance claim and excludes new allocation.
