# Architecture and ownership

Exam coordinates acquisition and clinical workflows under authenticated
authority. Domain determines native validity and constructs decision plans;
Store owns SQL transactions and durable identities with explicit database or
transaction handles. Interop maps committed observations to FHIR and performs
remote effects after native acceptance.

Handheld owns source production and durable local spool. The browser owns bounded
volatile source buffers in its current page. The SDK journal is authoritative for
server waveform progress; Store keeps a verified projection. Final evidence is an
immutable manifest with verified indexes/events, not live monitoring or a UI cache.

| Dimension | Authority |
|---|---|
| Grant/session/membership and current generation | Store |
| Attempt/fence reservation | Store |
| Source coverage and pending bytes | Device spool/current browser page |
| Durable waveform prefix and terminal integrity | SDK journal/index |
| Frozen technical acquisition evidence | Verified manifest |
| Native acceptance and observations | Atomic Domain/Store result |
| Delivery intent/attempt history | Store outbox |
| External confirmation | Strict matching remote observation plus safe confirmation |
| Optional monitoring | Disposable sidecar peers/slots only |

A per-stream effect gate is acquired before SQL locks. Keep it until actual
storage work is quiescent, including after a database backend crash. Lock order
is encounter, acquisition/authority, generation/session, attempts in stable
stream order, evidence/review, observation/intent. No network runs under those
locks. Revocation closes new authorization. The one exact historically authorized
group may enter before its original monotonic admission cutoff and settle.
Staging is SQL-free; only a durable receipt can release source credit. The gate
persists across unknown outcomes until actual storage/OS quiescence.

Native acceptance is independent of mapping/configuration/destination. Manual
pulse has immutable manual evidence, not a dummy stream. Browser microphone,
paired audio/ECG and PLX share source-neutral review; PLX has no waveform index.
Store enforces one active acquisition per encounter/profile. Separately, each
artifact root admits one active source acquisition and at most two native writers
for that acquisition; distinct profiles do not bypass root capacity.

Weld composes `mf_exam`; Handheld and Preview are direct Mix packages. Preview
runs in a separate OS BEAM with concrete media providers. Domain, Store and
Interop remain private. The system has one waveform recording path and one
supported storage backend.

Finalization closes admission in `settlement_pending`, then atomically freezes
one bounded canonical input in `finalizing`. Verification installs exact
content-addressed index/manifest files outside SQL locks; one short compare-and-promote enters `sealed`. Blocked states preserve the same evidence. There is no
persistent candidate table. Four control and eight effect connections plus
root-owned try-only ordinary/urgent permits bound unrelated control progress.

Handheld uses independent stream owners and immutable batch files. Browser
capture uses 30 transfer buffers and drains at zero credit without waiting for
another frame. Its 28-operation hello ceiling is capped at 16 on stream open. Optional source-indexed media slots coalesce wakes and retain
uncertain capacity until actual cleanup. See the current acquisition specification
for numeric budgets, mutation rules and qualification obligations.

## Current capture implementation

Capture uses revision-4 bounded inline chunks, exact predecessor record
references and independently verified range playback. Revision-3 wire, receipt,
SQL and source spool contracts remain unchanged. Store's facade delegates
cohesive authority, effects, attempts and settlement helpers; pure phase policy
interprets snapshots under the documented locks. Root ownership remains one
GenServer with pure gate, ledger and control policy modules.

Authorization and projection are separate short transactions around SQL-free
physical work. Automatic maintenance is an implemented quiescent root operation
following startup reconciliation, with explicit evidence pins and conservative
retention of unknown files. Source and installed qualification are distinct;
Elixir, PostgreSQL, native and physical-volume results require execution of the
actual candidate and are not implied by source edits or offline vector checks.
