# Spool and recovery

This guide specifies Handheld's local persistence format, remote acknowledgment
accounting and recovery boundaries. It applies to revision-3 namespaces only.

## One root lock, independent queue owners

A session owns one exclusive OS `flock` and an exact persisted acquisition,
device, profile, encounter, boot and API identity. A root owner grants each queue
to exactly one monitored process. Audio, ECG and event owners have independent
mailboxes, metadata, ACK state and upload registrations. Losing the root owner
or lock retires its queues. A stale producer never opens a replacement queue.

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

## Event-only profile

PLX keeps `events/<sequence>.rec`: a SHA-256 prefix and exact canonical SDK
`MeasurementEvent` bytes. It preserves characteristic bytes, sparse metrics,
statuses and qualified or unknown source time without waveform allocation.
`events/binding.json` rejects generation rollback; it grants no authority.
An event ACK binds exact event ID/fingerprint. Before deletion, synchronize the
complete authenticated final inventory in `events/seal.json` and verify all
surviving bodies. A crash resumes against the identical inventory, including
an event whose individual ACK was lost. Waveform receipts never acknowledge events.
