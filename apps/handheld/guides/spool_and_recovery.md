# Spool and recovery

For the complete runtime and package integration diagrams, see the repository
[architecture guide](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/architecture_and_roadmap.md).

This guide specifies Handheld's local persistence format, remote acknowledgment
accounting and recovery boundaries. It applies to revision-3 namespaces only.

## One root lock, independent queue owners

A session owns one exclusive OS `flock` and an exact persisted acquisition,
device, profile, encounter, boot and API identity. A root owner grants each queue
to exactly one monitored process. Audio, ECG and event owners have independent
mailboxes, metadata, ACK state and upload registrations. One additional BEAM
custodian owns the root's OS lock Port independently of these workers. Killing
the root cannot close the lock while a queue is still executing an admitted
filesystem call. A stale producer never opens a replacement queue.

Queue release requires its exact ownership token after the synchronous callback
has returned and descriptors have closed. A process `DOWN` alone does not prove
this. Unknown queue/root death or observed loss of the custodian/lock fails the
whole writable VM closed. A handled storage failure can retire normally and
leave its uncertain bytes for verification on reopen; it never fabricates a
successful write or receipt.

Root shutdown drains registered queues within one 30-second budget, then waits
for the lock helper to exit. Spool child specifications allow 35 seconds, and
Session inherits that specification rather than replacing it with a shorter
timeout. An unresolved drain fails the VM closed while the custodian still
holds the lock. A normal queue termination or known initialization refusal
returns its token without granting a new owner authority over an active call.

Identity, source-start, result, provisional/event inventory and command-ledger
writes execute in the root GenServer. Caller death cannot orphan a metadata
write outside this lifetime. Before root acquisition, Session only reads and
validates its existing identity and performs network admission. Root directory
preparation and lock acquisition precede any source or metadata mutation.

A fresh `namespace.json` is exactly schema `mf_handheld.spool`, revision `3`.
An old or nonempty unrecognized root is preserved and refused. There is no
migration, legacy scan, reset or automatic deletion of installed evidence.

## Immutable waveform batches

Each installed waveform file is named `<first_sequence>-<first_sample>.batch`.
Both counters are canonical unsigned decimal integers. Its bytes are:

| Component | Encoding |
|---|---|
| Magic | Four ASCII bytes `MBQ1` |
| Record count | Unsigned 32-bit big-endian, 1–64 |
| Each record | Unsigned 32-bit big-endian byte length, then exact bytes |
| Digest | SHA-256 of all preceding bytes, 32 raw bytes |

The sum of record payloads is at most 262,144 bytes; total file size is at most
262,440 bytes. A record is a complete MEX1 frame or canonical local gap JSON.
All frame records in one batch have one stream, source epoch, descriptor and
configuration epoch, with exact contiguous sequence/sample coordinates. A gap
must be the only record in its batch. Its exact keys are `id`, `first`, `end`,
`first_sequence`, `next_sequence`, `irreversible` and `cause`; coordinate values
are canonical unsigned decimal strings. Sample-only gaps are legal. An ID has
at most 92 ASCII identifier bytes so `gap-` plus ID fits the 96-byte wire limit.

Validate the whole proposed batch and quota before installation. Write one
exclusive temporary, synchronize it, exclusively link the immutable final
name, and synchronize the directory before advancing the local cursor. No
partial batch installation is acknowledged. Uncertain write/sync/install
outcomes retire the owner; recovery verifies the surviving file, synchronizes
its file and directory, and derives the actual known local tail.

The reference profile uses five audio frames per batch (100 ms), one ECG frame
per batch (100 ms), and a separate batch at a known gap or final short tail.
Audio has 60 MiB / 90,000 retained-record maximums; ECG has 4 MiB / 10,000. An
explicit `spool_limits` map may select a smaller real byte quota that still fits
a legal batch plus the witness reserve; profile keys and maximums are validated.
Capacity includes framing and checksum bytes. The physical check reserves at least
1 MiB plus twice the next installation size and 16 free inodes for witness and
cleanup operations. Unknown storage headroom fails closed. Owner state retains
metadata and fingerprints, not duplicated raw payloads; an uploader reads and
verifies one bounded batch at a time.

## Produced, local and remote positions

Three positions serve different purposes:

| Position | Meaning | Evidence |
|---|---|---|
| P | Last known physical/source production watermark | `source.json`, nominally once per second and at stop |
| L | End of contiguous verified installed local batches | Batch contents and exact coordinates |
| D | Authenticated remote durable prefix | Persisted binding plus nine-field receipt in `ack.json` |

P may lead or lag L. A full spool preserves actual last produced coordinates
and an interruption even if its final in-memory batch could not be installed.
It never pretends those bytes reached L. On restart the retained tail comes
from verified batches and D, including when all covered files were reclaimed.
A saved P alone cannot create continuity or turn an unknown tail into a gap.

A surviving batch may straddle D. Recovery verifies its full checksum and
semantics, proves that D is an exact record boundary, and replays only the
suffix. Overlap, holes, conflicting records, or a receipt cutting a frame or
gap cause refusal. A restarted physical source ends at the verified local tail
with `source_reset`; it does not regenerate the missing physical interval.

## Binding, receipts and reclamation

A waveform binding contains acquisition, profile, canonical generation,
connection incarnation, stream, fence and journal ID. A receipt contains only
stream ID, source epoch, descriptor reference, fence, journal ID, journal
generation/digest and durable sequence/sample. Volatile staged positions never
appear in it. `durable` may be unsolicited; `stream_closed` is a separate
terminal fact with its receipt, status and optional reason, not an index digest.

Activation parses before field access, checks exact identity and monotonic
progression, then independently proves local coverage. A changed fence requires
an authenticated host handoff of the actual previous receipt, successor and
imported prefix. When earlier open replies were lost, the host also supplies
verified ancestor receipts, newest first. The device checks each intervening
identity-only journal back to its stored ACK. It verifies the authenticated handoff assertion and retained local
coverage, not the host's filesystem.

Before reclaiming, reverify each complete relevant batch and synchronize the
canonical binding/receipt witness. Reclaim only whole batches ending at or
before D, then synchronize the directory. A partly covered file remains
immutable and fully charged against the quota. Startup permits one bounded
sweep for an already persisted ACK. Normal ACKs visit only newly covered batches; an identical witness requires
no new durable write. Stale or invalidated
bindings cannot replace the witness or release credit.

## Wake-driven upload and bounded authority

Registration binds the current uploader PID, connection binding and a unique
wake token. It returns the latest local watermark. A commit or source stop
sets one coalesced wake; an atomic snapshot clears it while returning current
state. A concurrent commit is included or emits another wake. No raw payload
is sent in notifications. Uploader/connection death invalidates registration.

Each reserved operation records ID, fingerprint, encoded bytes, kind, first
and ending sequence/sample. Credits are independent dimensions. Frame pressure
sends one immediate explicit checkpoint even without another producer record.
While it is outstanding, unsolicited receipts may prove coverage but cannot
complete that correlation or authorize a later suffix. A gap first drains all
frames, then commits alone and needs no redundant empty checkpoint. A fresh
refusal invalidates the entire connection, retains uncovered bytes and requires
confirmed D before replay; there is no in-band suffix refund.

The control owner polls every 100 ms and probes both streams every fifth
completed cycle independently of preview. Live monotonic authority comes only
from a verified binding/boot/nonce response and never from an ACK. Disconnect
may permit local production only until the last unexpired production deadline.
Reconnect starts at 250 ms and doubles to 5 s with bounded jitter. Capture
reconnect uses the earlier of the latest authenticated production deadline and
the session deadline. Finalization-only reconnect uses the session deadline.
Blocked finalization does not restart a terminal attempt.

## Independent command persistence

`DeviceControl` owns the unchanged `monitor.json` ledger with at most 4,096
exact command/result witnesses. Existing exact readback remains possible at
capacity; new work is refused without evicting history. It supplies exact
cached/missing state and actual capacity to `ControlInterlock.device_decide/4`.

After audio batch commit, the producer atomically reserves the first eligible
post-command committed boundary and sends metadata only. It never overwrites
that boundary with a later batch. The control owner verifies ticket, boot,
source, binding, deadline and epoch, then persists result and derived gain
before publishing the new snapshot. Applied results name the actual first
sample of that committed batch. Expired, missing or uncertain boundaries are
rejected or unknown; current gain cannot resolve an older unknown command.

Optional `Monitor` reads one disposable latest batch only after this boundary
notification. It drops a batch while its configuration outcome is pending,
checks 200 ms local freshness and renders only the specified mono PCM form.
Preview-disabled acquisition allocates no Monitor worker, encoder or transport.
The optional bounded hash trace runs in Monitor and has no source durability role.
When explicitly enabled for qualification, each trace append is at most 512
bytes and uses the root owner with a two-second caller timeout; the existing
one-MiB total trace cap remains. This diagnostic mode shares filesystem service
with root metadata and may delay command-ledger writes. Normal media offers and
trace-disabled monitoring never call the root for trace IO; waveform queue
mailboxes remain independent.

## Bounded metadata recovery

`Spool.Metadata` owns the accepted record/cache counts, file-specific read
ceilings and duplicate-key rejection. Ordinary metadata remains bounded at
4,194,304 bytes. A reader checks the file type and size before opening and then
reads at most the selected ceiling plus one byte, so later growth cannot make
the read unbounded. Root metadata writes reject bytes above that same ceiling
without replacing the installed witness.

The local SDK validators accept identifiers up to 256 UTF-8 bytes. A JSON
control byte can require six encoded bytes. Consequently the complete 100,000
entry event inventory (`inventory.json` or `events/seal.json`) has a conservative
ceiling of 160,800,001 bytes. The complete 4,096-entry command ledger has a
36,345,401-byte ceiling, including repeated identifiers, maximum counters and
the escaped 96-byte reason. Normal revision-3 wire identifiers are narrower;
these ceilings preserve every shape accepted by the existing storage validators.
Source byte/record quotas are unchanged and these ceilings do not reserve disk
space or authorize new source records.

A maximum-size inventory is a substantial allocation and disk write, even
though the read is bounded. Runtime qualification must measure the configured
host's capacity. Default tests cover valid data above the former four-MiB
ceiling and sparse over-limit rejection. The `metadata_stress` test is excluded
by default and exercises the full accepted count and escaped identifier width
only when explicitly selected.

## Failure outcomes

Session preflight/configuration failures exit with
`{:shutdown, {:handheld_failure, safe_code}}` after applicable resource cleanup,
rather than raising a raw JSON/file/configuration exception to a Task logger.
Spool call failures similarly remove request data from their exit context.
These are failure exits, not evidence that an admitted write did not occur.
An admitted batch with an uncertain effect still returns
`{:error, :outcome_unknown}` before its owner retires.

## Event-only profile

PLX keeps `events/<sequence>.rec`: a SHA-256 prefix and exact canonical SDK
`MeasurementEvent` bytes. It preserves characteristic bytes, sparse metrics,
statuses and qualified or unknown source time without waveform allocation.
`events/binding.json` rejects generation rollback; it grants no authority.
An event ACK binds exact event ID/fingerprint. Before deletion, synchronize the
complete authenticated final inventory in `events/seal.json` and verify all
surviving bodies. A crash resumes against the identical inventory, including
an event whose individual ACK was lost. Waveform receipts never acknowledge events.

## Local open deadlines and late replies

The existing Session owner chooses each waveform and optional monitor open
cutoff before starting its worker. It is the minimum of the original remaining
local authority, the session deadline, and a 6,000 ms request allowance.
`Transport.connect/3` carries that same cutoff through TLS connection and
WebSocket upgrade. `Transport.request_until/4` checks it before sending and after
receiving the correlated reply. These local monotonic values never enter
`medfabric.acquisition.v3`; Exam independently caps its own open/prepare work.

`Paired.activate_open/6` checks the original cutoff and the current exact control
connection before `Spool.activate/4` may persist W or reclaim any covered batch.
A heartbeat can renew session authority but cannot extend an in-flight open.
A late or superseded reply returns `:open_deadline_elapsed` or
`:stale_open_reply`, retaining the original watermark and all replayable bytes.
Paired workers return typed `{:stream_open, reason}` failures to Session; they do
not run a private retry loop. Session owns reconnect, generation and cancellation.
The control, audio, ECG and optional monitor connections remain separate.

The server can still be settling admitted storage work after this local request
expires. Client timeout does not cancel the server's write or authorize another
writer. A later Session reconnect obtains a fresh fence only after Exam proves
quiescence and reconciles the durable prefix. Authenticated W is persisted before
whole covered MBQ1 batches are removed; a straddling batch remains replayable.

Focused local checks from `apps/handheld`:

```sh
MIX_ENV=test elixir ../../build_support/run_project_qc.exs native_test \
  test/open_deadline_test.exs test/spool_receipt_test.exs \
  test/session_cleanup_test.exs test/wire_test.exs
```

These ExUnit checks require the pinned Elixir/OTP toolchain and real locked
project dependencies. Offline source and vector checks do not establish a runtime
pass.
