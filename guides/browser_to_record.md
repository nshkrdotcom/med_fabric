# Browser microphone to native review

This guide follows browser microphone capture from patient authorization to
clinician review. An authenticated patient first creates a page-bound acquisition
through
`POST /encounters/:encounter_id/acquisitions/browser` with a bounded page instance
and stable creation request ID. The server allocates authority identity. The page
then connects to the authenticated browser stream endpoint, supplies actual
source descriptor/provenance in revision-3 hello and receives generation/fence,
credit and verified starting receipt before sending MEX1 frames.

Exam owns the microphone/worklet assets. At most 30 frame buffers cover assembly,
transferred messages, retained pending and in-flight data. Hello offers at most
28 operations, and stream open caps outstanding records at 16 operations and
262,144 encoded bytes. Credit accounts for full encoded records. Durable receipts
establish which records the browser can release.
Backpressure must account for source loss rather than assume the microphone
paused.
Actual rate/resampling and timing uncertainty are recorded without calibration
claims. Exact BigInt counters use canonical decimal strings.

Stop production, account for actual partial tail, send the short final batch,
checkpoint and await durable coverage, then record the stream terminal and request finalization.
`settlement_pending` and `finalizing` report asynchronous progress; the exact
promoted digest arrives only in `sealed`. Polling does not create another job.
The final source tail is neither padded nor silently discarded. Same-page exact replay is allowed only with retained continuity
and fresh authorized binding. Page death/reload preserves the verified prefix as
interrupted; a new page normally creates a new acquisition/epoch.

Clinicians review the common immutable manifest and verified bounded segment
route. WAV is a descriptor-derived playback projection. Gaps remain explicit.
Review of a sealed waveform does not by itself produce a clinical measurement. Manual pulse entry creates separate native evidence for the clinical decision
transaction. Optional monitoring and talkback do not record evidence.

Direct talkback requires both cooperating clients to maintain a nonce/call-bound
authority interval of at most 30 seconds from monotonic request start, renewed by
default at 10 seconds. Failed renewal, signaling loss, closure or expiry tears
down tracks/peer/audio/timers; resume cleans up before further setup. Server
signaling cannot impose a hard cutoff on suspended/noncooperating P2P peers.

## Chunk storage and reply authority

Browser microphone uses the same revision-4 chunk writer and three-phase
host effect path as paired streams. The host authorizes briefly in SQL, releases
all locks before physical work and projects the conclusive receipt afterward.
Current authority and exact socket incarnation are checked at reply time.
A delayed reply on a retired binding cannot refund the page's credit.

A reconnect references its verified predecessor range without copying historical
waveform files. The promoted revision-4 manifest retains exact authenticated
chunk slices; bounded playback verifies each slice before projecting a WAV.
Background cleanup pins all durable receipts and complete predecessor chains,
including disconnected pages, and never removes completed clinical evidence.
