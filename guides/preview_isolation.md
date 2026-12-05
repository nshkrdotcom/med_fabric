# Optional monitoring isolation

Run `mf_preview` 0.6.0 in a separate OS BEAM with `med_ex_opus` 0.4.0 and
`med_ex_rtc` 0.3.2. Exam and Handheld do not install native providers.
Monitoring produces a disclosed, ephemeral, lossy rendition. No preview byte, RTP
timestamp, listener, encoder or sidecar response is evidence or capture authority.

## Source and relay ownership

Handheld synchronizes each immutable raw batch before notifying mandatory
`DeviceControl` of the exact committed boundary and offering an optional latest
monitor batch. Preview disabled means no Monitor worker. The durable command
ledger remains available independently of media. Pending derived configuration
may cause the disposable rendition to drop a batch; raw evidence is unaffected.

Exam uses bounded exact source registrations, not hash collision slots. A
registration binds acquisition, kind/profile, generation, epoch, descriptor,
current connection owner and unique token. Default relay concurrency is four
workers (configurable 1–8), with at most 64 sources, one in-flight request per
source and one latest replacement. Source offer never awaits HTTP or a media
transaction. Browser frames are initially untrusted candidates; the optional
worker performs a try-only current-binding authorization before publication.

Named feed and signaling Finch pools are independent, finite HTTP/1 pools.
Feed dispatch uses one absolute 200 ms budget, including authorization and
connection/body work; redirects, retries and hidden waiting admission are not
used. Each signaling operation uses a fresh HTTP/1 connection. Offers have an
8-second budget, close has an 11-second proxy budget for the sidecar's
8-second cleanup, and status/renew have a 2-second budget.
An unknown request remains unavailable until actual retirement; a Task
timeout cannot grant replacement capacity. No optional check uses the reserved
control database pool.

The optional worker pool and the root-owned authorization slot have different
lifetimes. If a feed worker dies while holding that slot, restarting Preview's
optional supervisor does not clear it: a process `DOWN` is not proof that its
database checkout retired. Preserve this fail-closed state until the actual
operation returns or the host undergoes its controlled stop/start and recovery
procedure. Raw acquisition remains independent of the quarantined slot.

## Sidecar bounds

The authenticated loopback feed accepts exactly 1,968-byte mono 48 kHz s16le,
960-sample MEX1 monitor frames with exact source kind/profile headers. Its
source index visits only eligible viewer tickets. Each viewer owns one latest
slot and coalesced wake, one encoder operation and one RTC submission. There is
no media polling loop or raw payload mailbox stream. Intake limits are eight
feed requests and four signaling requests, with finite listener connections.
Peer defaults are 32 total / four per source, and the existing 100/s viewer
rate cap remains.

Peer operation IDs are consecutive positive uint64 integers within one Opus
incarnation. Successful admission advances the counter; exhaustion retires the
encoder. Only the last ID and pending operation are retained. On encoder
replacement, old resources must quiesce and old completion messages are drained
before restarting at 1. A caller timeout retains the actual owner and capacity;
uncertain cleanup quarantines the reservation rather than spawning a replacement.
RTC confirms asynchronous packet submission with its ordered statistics query.
Its separate peer lease expires even before the first packet; a known stale
packet does not shorten the lease.

## Independent authorization and clocks

Signed capabilities bind purpose, acquisition, source kind/profile, generation,
epoch, descriptor, viewer/session, issue time, expiry and nonce. Maximum signed
lifetime is 25 seconds, with verified clock uncertainty at most two seconds
subtracted conservatively. Renewal requires a fresh Exam authorization for the
same scope. Recheck before allocation, signaling, fanout, encoding and actual
RTC submission. A changed grant cannot reuse an old pending packet. A tokenized
expiry/idle timer closes silent peers; local freshness is at most 200 ms and idle
expiry is 65 seconds. Neither activity nor status renews authority.

Monotonic timestamps are local to each process; sidecar receipt time does not
prove capture wall-time freshness. Already admitted work or network packets can
settle after revocation/expiry. The signed sidecar grant does not include Exam's
connection incarnation: a prior request already sent may reach the same still
valid source grant, but cannot cross changed source/generation/viewer claims.
No claim of instantaneous remote per-connection revocation is made.

## Qualification

Run absent/invalid/stalled/killed sidecar, source/viewer churn, grant replacement,
encoder/RTC faults, delayed expiry, exact wake races, saturated listener/pools,
unknown cleanup and raw byte equality in separate OS processes. Verify the real
pinned codec and receiver, direct and relay-only media, plus the full monitor-on
1,740-second ext4 run. Package smoke or mocked native build tests do not prove
these gates. Record PASS/FAIL/BLOCKED/NOT RUN and exact artifacts without treating
missing prerequisites as success.

## Capture revision and deadline isolation

Revision-4 raw capture changes neither Preview's authority nor its ephemeral
payload contract. Slow chunk fsync and predecessor confirmation hold root stream
custody without SQL transactions, so Preview's bounded read lane and mandatory
control can remain independent. A queued or expired Handheld optional monitor
open shares the session owner's original local open cutoff; it cannot start a
private retry loop, extend capture authority or activate a retired generation.
Run monitor churn and stale-response cases after focused capture regressions,
and retain per-stream production/ACK timing and drop counts in qualification.
