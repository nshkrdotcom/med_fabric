# Architecture and ownership

> **2026-12-06 candidate update:** Current coordinated targets are MedEx 0.7.1,
> Opus 0.4.1, RTC 0.3.3 and Fabric 0.6.1. Historical versions and results below
> describe the earlier snapshot; they do not qualify this candidate. See 0021
> and the current release matrix for implementation and qualification status.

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

## Current architecture — Med Fabric 0.5.0 candidate

This view describes source `a2b39b2` (release/0.5.0), paired with MedEx
`1208bdb`. The 0.4.0 source baseline is `708a7b4` on `main`. Earlier architectural
review snapshots (`f81743a` and SDK `7a71d5a`) predate the revision-4 storage
and capture-authority changes; their diagrams must not be used as the current
physical-storage or transaction topology.

### Six-package integration and build boundaries

Arrows in this diagram are ecosystem package dependencies; they are not network
connections or OTP supervision links. Private boxes are composed source, not
separately published applications. Third-party dependencies are omitted here.

```mermaid
flowchart TB
  subgraph Fabric[Med Fabric 0.5.0 - source coordinator]
    direction TB
    subgraph Exam[mf_exam - Weld artifact]
      E[Exam / Phoenix composition]
      E --> D[Private Domain]
      E --> S[Private Store]
      E --> I[Private Interop]
    end
    H[mf_handheld - direct Mix]
    P[mf_preview - direct Mix]
  end
  subgraph SDK[MedEx source workspace]
    subgraph Base[med_ex 0.6.0 - Weld artifact]
      C[Private MedCapture] --> K[Private MedCore]
    end
    O[med_ex_opus 0.4.0 - direct Mix]
    R[med_ex_rtc 0.3.2 - direct Mix]
  end
  Exam --> Base
  H --> Base
  P --> Base
  P --> O
  P --> R
```

No ecosystem dependency runs from the SDK to Fabric, from one provider to
another, or from Exam/Handheld to the native providers. Exactly six public
packages exist; `med_fabric` is not a seventh Hex package. The authoritative
catalog is `build_support/release_matrix.json`; the Exam projection comes
from `build_support/weld.exs`. A source project is not its installed artifact.

| Package / version target | Source path | Ownership |
|---|---|---|
| `med_ex` 0.6.0 | SDK root / `core/med_core`, `core/med_capture` | Technical values, timing, frame/receipt/credit, local recording, verification |
| `med_ex_opus` 0.4.0 | SDK `extensions/med_ex_opus` | Concrete owner-bound encoder and external C Port; unchanged released archive |
| `med_ex_rtc` 0.3.2 | SDK `extensions/med_ex_rtc` | Concrete owner-bound WebRTC/RTP peer, lease, freshness and closure |
| `mf_exam` 0.5.0 | `apps/exam` + three private core components | Clinical authority, source ingress, durable state and delivery |
| `mf_handheld` 0.5.0 | `apps/handheld` | Local source production, durable spool, device control and replay |
| `mf_preview` 0.5.0 | `apps/preview` | Isolated ephemeral monitoring only |

For the SDK module map and storage internals, see
[MedEx architecture](https://github.com/nshkrdotcom/med_ex/blob/main/guides/architecture_and_roadmap.md)
and its technical contract. Provider APIs are independent of the host RPC
schema. The following diagrams describe Fabric's composition of these primitives.

### Runtime integration and failure domains

Solid arrows show data/authority interactions, not package dependencies.
Dashed arrows are optional derived monitoring or independent talkback. The
filesystem and PostgreSQL have different durable facts; neither can replace
an exact identity or a missing proof from the other.

```mermaid
flowchart TB
  subgraph Source[Handheld OS BEAM]
    A[Paired source or PLX events] --> Q[Immutable per-stream spool]
    Q --> U[Bounded uploader / current binding]
    Q --> DC[Mandatory device control ledger for paired profile]
    Q -. derived monitor .-> M[Optional Monitor]
  end
  Patient[Patient browser / finite PCM buffers]
  Clinician[Clinician browser]
  subgraph ExamVM[Exam OS BEAM - authoritative]
    EP[Phoenix endpoint / sockets]
    EP --> AUTH[AcquisitionWorkflow / Ingress]
    AUTH --> RT[Root gate and exact effect authorization]
    RT --> W[MedEx StreamWriter / File]
    RT --> ST[Store / control and effect lanes]
    F[AcquisitionFinalizer / Manifest] --> W
    F --> ST
    REV[Review / Domain] --> ST
    DL[DeliveryWorker / Interop] --> ST
    EP --> REV
    EP --> VG[Optional PreviewGateway]
    AUTH -. committed ECG / derived feed .-> VG
  end
  U -->|TLS acquisition v3| EP
  EP -->|current durable receipt ACK| U
  Patient -->|Authenticated PCM / events| EP
  Clinician -->|Review / verified playback| EP
  W --> Disk[(Exclusive v4 artifact root)]
  F --> Disk
  ST --> DB[(PostgreSQL revision 3)]
  DL --> FHIR[FHIR R4 destination]
  M -. disposable monitor .-> EP
  VG -. bounded loopback feed / signaling .-> PE
  subgraph Sidecar[Separate Preview OS BEAM - no DB / raw root authority]
    PE[Bandit endpoint / Feed] --> Peer[Viewer peer]
    Peer --> OP[Opus Port]
    Peer --> RTC[RTC / native WebRTC]
  end
  RTC -. optional RTP .-> Clinician
  Patient <-->|Independent direct talkback| Clinician
```

The browser and Handheld are alternatives for authoritative source input, not
additional recorders on the server. Handheld local source durability permits
replay; browser retention is bounded to the live page. PLX is event-only and
manual pulse is immutable native evidence. Neither fabricates a waveform.
Preview's monitor frame is a derived representation, not an evidence segment;
raw recording and command persistence proceed when Preview is absent. Talkback
is a separately authorized, cooperating-client direct P2P flow. Server-side
signaling cannot forcibly stop an already established direct peer path.

### Contributor module map

Paths below are relative to this repository; module names describe roles, not
new public APIs. Source-level dependency checks and exact installed inventories
remain separate qualification obligations.

| Source layer | Main implementation / responsibility |
|---|---|
| `apps/exam/lib/mf_exam_web/` | Endpoint, browser/device sockets, LiveViews, proxy identity, action and segment routes; exact principal/binding and response checks |
| `apps/exam/lib/mf_exam/acquisition_workflow.ex`, `acquisition_ingress.ex`, `acquisition_wire.ex` | Host v3 protocol, stream lifecycle, explicit group scheduling, current binding, exact protected SDK effects |
| `apps/exam/lib/mf_exam/device_root_lock.ex` and `device_root_lock/` | Actual root custody, serialized monitors/permits, `Gate`, `Ledger`, `Control` pure policy and `Filesystem` checks |
| `apps/exam/lib/mf_exam/acquisition_recovery.ex`, `chunk_reclamation.ex` | Startup proof against SQL catalog, retained evidence and bounded quiescent cleanup |
| `apps/exam/lib/mf_exam/acquisition_finalizer.ex`, `acquisition_manifest.ex`, `acquisition_expiry.ex` | Durable phase scheduling, freeze, verified index/manifest install, exact promotion and bounded expiry |
| `apps/exam/lib/mf_exam/acquisition_reviews.ex`, `delivery_worker.ex`, `context.ex` | Verified source selection, native decision orchestration, explicit db/effect context, pinned delivery work |
| `core/domain/lib/mf_domain/` | Pure Evidence, NativeValue, DeviceMeasurement and Review; explicit actor/time and native plans |
| `core/store/lib/mf_store/` | Postgres context, Encounters, DeviceSessions, AcquisitionSessions, MeasurementEvents, DeviceCommands, Records, Deliveries, Recovery; all SQL facts |
| `core/store/lib/mf_store/acquisition_sessions/` | Authority, Effects, Attempts, Settlement and pure Policy; narrow source/fence/phase responsibilities behind facade |
| `core/interop/lib/mf_interop/` | FhirClient, Observation, JSON: checked exact representation and typed remote outcomes, not native decision ownership |
| `apps/handheld/lib/mf_handheld/` | Session, Paired, PLX adapter/peripheral, Spool and batch/metadata/plan, Transport/Wire, DeviceControl, optional Monitor |
| `apps/exam/lib/mf_exam/preview_gateway.ex`, `apps/preview/lib/mf_preview/` | Exact registrations and HTTP slot custody at Exam; separate Feed, Capability, Timeline, Peer and Endpoint in Preview |

### Exam startup and supervision

The following ordered tree is for a configured reference host. Child order is
significant under `rest_for_one` (`apps/exam/lib/mf_exam/exam_application.ex`).
Schema and recovery are startup steps returning `:ignore` on success, not
permanent worker PIDs. The unconfigured application starts only PubSub and
Endpoint without a live server; a configured listener cannot bypass validation.

```text
MedFabric.Exam.Supervisor [rest_for_one]
  01 Phoenix.PubSub
  02 DeviceRootLock / RootOwner (independent OS lock guardian)
  03 Postgres control / Database (4 connections)
  04 Postgres effect / EffectDatabase (8 connections)
  05 schema validation and initialization [startup step]
  06 AcquisitionRegistry (unique)
  07 Writers [DynamicSupervisor, one_for_one]
  08 AcquisitionRecovery.startup [startup step]
  09 Phoenix Endpoint
  10 background [one_for_one]
       AcquisitionFinalizer
       AcquisitionExpiry
       DeliveryWorker
       PreviewSupervisor [optional, one_for_all]
         PreviewFeedFinch
         PreviewSignalFinch
         PreviewGateway
```

`DeviceRootLock` is a GenServer plus an independent guardian, not a collection
of policy GenServers. The root's pure Gate/Ledger/Control calculations govern
single-use effect admission, stale-snapshot remeasurement, ordinary/urgent
control permits, writer/verification/playback capacity and custody. One root
admits one active acquisition and at most two native writers; the separate
encounter/profile constraint lives in Store. Default root quotas are 2 GiB
memory accounting, 16 GiB disk and four million directory entries. Playback
has two root slots; verification defaults to two workers (one while capture
is active), configurable within the documented range. A 512 MiB accounting
charge is not an RSS cap. See [resource qualification](resource_qualification.md).

### Capture: authority is not durable I/O

The stream gate is held before SQL scope, through actual physical retirement.
The short authorization transaction produces an exact single-use authorization;
no SQL lock spans a storage barrier. The admission cutoff includes checkout,
lock and probe time. A subsequent projection transaction records conclusive
historical evidence even when the endpoint can no longer reply to that binding.

```mermaid
sequenceDiagram
  participant S as Current source binding
  participant I as Exam ingress owner
  participant G as Root gate / custody
  participant DB as Store effect lane / SQL
  participant W as MedEx writer / File
  S->>I: Current bound waveform frame or gap
  I->>G: Retain stream gate
  I->>W: Stage immutable values (no disk or SQL)
  W-->>I: Staged, pressure and oldest pending time
  Note over I,W: Explicit checkpoint timer / pressure / drain
  I->>DB: Authorize exact group and prior receipt (short transaction)
  DB-->>I: Exact authority, original admit_by; release SQL locks
  I->>DB: Transaction-free effect responsiveness probe
  I->>G: Consume single-use authorization
  I->>W: Submit exact group (separate wait_until)
  W-->>I: Durable Receipt after v4 chunk barrier
  I->>DB: Project conclusive receipt (short transaction)
  DB-->>I: Historical durable projection
  I->>I: Recheck exact current connection and authority
  I-->>S: ACK only if current; otherwise no stale response
```

A source does not reclaim on `Staged` or mere SQL existence. The root's
per-stream gate, exact generation, owner/fence and the SDK receipt are distinct
facts. Unknown outcomes require retirement and actual quiescence, not an
automatic retry. Known pre-admission refusal does not manufacture a durable
effect. Warm same-root handoff uses an exact verified predecessor reference;
cold startup confirms full referenced history and known receipts. Root claims
and resource reservations remain held while effects are uncertain.

### Settlement, verification and clinical acceptance

```mermaid
flowchart TD
  Cap[capturing] --> SP[settlement_pending: close new source admission]
  SP --> Set[Settle admitted effects / terminals or event inventory]
  Set --> Fr[Freeze one bounded immutable input]
  Fr --> Fin[finalizing]
  Fin --> V[Bounded worker: verify journals, install indexes and manifest]
  V --> CAS{Exact SQL compare and promote?}
  CAS -->|Yes| Seal[sealed]
  CAS -->|Blocked / exhausted| Bl[verification_blocked]
  SP -->|Cannot establish pre-freeze integrity or capacity| IB[integrity_blocked]
  Bl -->|Explicit same frozen digest retry| Fin
  Seal --> Rev[Authorized source-neutral review]
  Rev --> Nat[Pure Domain plan]
  Nat --> Commit[Atomic Store review / observations / intents]
  Commit --> Map[Pin Interop mapping, resource, identifier and destination]
  Map --> Send[Bounded delivery and reconciliation]
```

The diagram omits permitted disclosure and pre-freeze recovery transitions;
see the [acquisition specification](acquisition_spec_v0_4.md) for the exact
phase contract. `AcquisitionFinalizer` scans persisted due phases at startup
and on one one-second scan timer; no durable candidate table or named wake
ETS table is needed. It retains a job until its result/deadline is reconciled,
worker exit is observed **and** root verification retirement is confirmed.
A five-minute absolute deadline fences later promotion; a timed-out job can
continue to own physical resources. The frozen digest and two-attempt budget
are persisted; a new poll cannot launch another verifier for the same job.

Clinical acceptance does not invoke FHIR mapping. Valid native decisions and
intents commit atomically even without an export destination. Interop runs
only after commit; a post-invocation transport exception can be an unknown
remote effect. Store's safe-repeat and safe-confirmation predicates govern the
outbox independently of the native decision. Review of verified segments does
not assert hardware fidelity or clinical suitability.

### Handheld: spool custody across process death

```mermaid
flowchart TB
  C[Independent lock custodian: OS flock Port]
  R[Root Spool owner: metadata / grants]
  C -. monitors .-> R
  R -. monitors .-> C
  R --> A[Audio queue owner]
  R --> E[ECG queue owner]
  R --> V[Event queue owner for event profile]
  A --> Q[Token-bound queue retirement evidence]
  E --> Q
  V --> Q
  Q --> K{All actual queue effects quiescent?}
  K -->|Yes| X[Custodian receives release token; helper exits successfully]
  K -->|No / uncertain| Halt[Writable VM fail-stop]
  C -. unexpected root or port loss .-> Halt
```

One root has one independent custodian, not a new public service. Queue grants
carry a token; bare `DOWN` cannot prove dirty I/O has ceased. Root metadata
writes go through the owner mailbox. The `Spool` implementation transfers the
lock Port to the guardian and waits for matching retirement proofs and helper
exit before orderly release (`transfer_lock/1`, `guard_lock/4`, `retire_queue/2`).
Unproved root/queue/guardian loss is a VM-wide fail-stop (`System.halt(1)`),
which is why an authoritative Handheld service must account for this failure
domain rather than share a VM indiscriminately. Queues are profile-dependent,
not necessarily all allocated at once. See the
[Handheld spool guide](../apps/handheld/guides/spool_and_recovery.md).

The source uses independent per-stream immutable revision-3 batches. A
current-binding remote receipt must be validated and its witness synchronized
locally before fully covered files are reclaimed. Partial batches remain.
Source production, command-result persistence and optional Monitor do not wait
for the viewer or for another queue owner.

### Optional monitoring: isolated peer and request lifetime

```text
MedFabric.Preview.Supervisor [rest_for_one; separate OS BEAM]
  Registry (unique)
  Feed (bounded source-indexed latest slots)
  Peers [DynamicSupervisor, one_for_one, bounded children]
    temporary viewer peer -> Opus encoder Port + RTC provider / peer
  Bandit (authenticated loopback HTTP/1)
```

```mermaid
flowchart LR
  S[Source offer / latest candidate] --> G[Exam Gateway current registration]
  G --> A[Try-only root-owned authorization slot]
  A --> F[Bounded feed HTTP owner]
  F --> T[Preview Feed: exact ticket / generation]
  T --> E[Latest payload + coalesced wake in atomic row]
  E --> P[Viewer peer: capability and freshness checks]
  P --> O[Opus operation]
  O --> R[RTC: recheck lease and packet freshness]
  R --> V[Disposable RTP]
  A -. uncertain DB checkout .-> Q[Keep root-owned slot quarantined]
  F -. unknown HTTP cleanup .-> U[Retain worker slot until actual retirement]
```

The feed and gateway conditionally replace related state together using
versioned ETS rows (`:ets.select_replace/2`, three bounded attempts in the
feed/gateway). Losing a race can drop disposable monitor data; it must not
restore an invalidated ticket or create an unbounded wake queue. The peer
lease is not packet freshness. A separate signaling grant owns its request
lifetime; local cancellation does not prove remote cleanup. Root-owned DB
authorization slots survive optional subtree restart when cleanup is unknown.
This is distinct from HTTP/feed slot retirement after actual cleanup. See
[Preview isolation](preview_isolation.md) for exact capability and timing bounds.

### Physical evidence and maintenance

```mermaid
flowchart LR
  SQL[(SQL v3 exact receipts and phase)] --> Rec[Startup reconciliation]
  D[(v4 chunks / indexes / manifests)] --> Rec
  Rec --> Root[Root admission and quiescent maintenance]
  P[Active writers / readers] --> Pin[Evidence pins]
  R[SQL receipts / predecessor chains] --> Pin
  F[Frozen input / promoted manifest / unknown files] --> Pin
  Pin --> Root
  Root -->|Proven quiescent, receiptless unpublished preparations only| Clean[Bounded reclamation]
  Root -->|Uncertain or pinned| Retain[Retain bytes and custody]
```

The root does not interpret old backup state as permission to erase newer
files. Exact physical quota charges include retained abandoned attempts. The
maintenance path cannot delete evidence still reachable from any current
receipt, predecessor, verified index, active reader, freeze or manifest.
See [operations and telemetry](operations_and_telemetry.md) and the
[failure matrix](failure_matrix.md) for restore and unknown-outcome actions.

## Architecture by release

These are historical source views, not compatibility or deployment procedures.
The source tags and public package tags are not always the same identity in
this repository. In particular the historical `v0.3.1` source tag is not an
`mf_exam` 0.3.1 Hex package. Current package targets are in the table above.
Earlier physical storage, SQL and wire identities are not supported by this
candidate.

| Release / source reference | Main design at that point | Transition |
|---|---|---|
| `mf_exam-v0.1.0-source` | Exam / Handheld / optional Preview; browser WAV and paired device path; Domain/Store/Interop | Explicit clinical review, durable outbox and source/preview separation |
| `mf_exam-v0.1.1-source`, `v0.2.0` | Same broad topology on MedEx 0.2.x; legacy browser media option | Encounter grants, fenced replay, evidence/clock validation and standalone Exam projection |
| `v0.3.1` (historical source maintenance tag) | Earlier device/browser recording architecture | Receipt progression, ingress retirement and monitor independence; not a current Hex target |
| `mf_exam-v0.3.0` | MedEx 0.4.0, unified waveform path and protocol revision 2 | Removed legacy browser recorder/provider facade; native decision separate from FHIR mapping |
| `mf_exam-v0.4.0` / 0.4.0 baseline | MedEx 0.5.0, acquisition wire/SQL/root/manifest/spool v3 | Staged vs Receipt vs Closed; explicit protected groups; freeze and promotion; isolated media |
| `a2b39b2` (0.5.0 candidate) | MedEx 0.6.0; storage/index/root/manifest v4, other contracts v3 | Split authority from I/O, exact predecessor range, explicit root custody/retirement and maintenance |

### 0.1.x and 0.2.0 — initial clinical composition

```mermaid
flowchart LR
  Browser[Browser microphone / talkback] --> Exam[Exam Phoenix]
  Exam --> Legacy[MedEx Capture / immutable WAV]
  H[Handheld durable source spool] --> Exam
  Exam --> Writer[MedEx fenced device StreamWriter]
  Exam --> Review[Domain review / Store]
  Review --> DB[(PostgreSQL / outbox)]
  DB --> I[Interop / FHIR]
  Exam -. optional .-> Preview[Separate Preview service]
```

The older design used separate browser PCM/WAV and device stream flows; a
legacy media profile could also run in Exam. The native review and outbox
were already important boundaries. Later early-release hardening strengthened
encounter membership, actual replay/receipt evidence, explicit gaps, clock
identity and file verification without introducing another clinical domain.
The source tag `v0.3.1` describes additional receipt, monitor and mapping
hardening of that earlier implementation.

### 0.3.0 — unified acquisition and native acceptance

```mermaid
flowchart TB
  B[Browser PCM] --> E[Exam acquisition ingress]
  H[Paired Handheld] --> E
  E --> W[MedEx StreamWriter / immutable journal and index]
  PLX[PLX events] --> M[Manifest / native evidence]
  W --> M
  Manual[Manual pulse evidence] --> R[Domain / Store review]
  M --> R
  R --> O[Atomic native decision and outbox intent]
  O --> I[Interop after commit]
```

The package 0.3.0 source view uses MedEx 0.4.0 and protocol revision 2. It
removes the separate browser recording API from the active host architecture.
Preview uses independent concrete provider packages. Native validity no longer
requires FHIR configuration or a successful mapping.

### 0.4.0 — explicit v3 progress and phase ownership

```mermaid
flowchart LR
  B[Current source binding] --> S[Stage group without durable ACK]
  S --> A[Authorized checkpoint / SDK Receipt]
  A --> D[SQL projection and current ACK]
  A --> F[Settlement / freeze]
  F --> V[Verify schema-3 evidence]
  V --> M[Promoted manifest]
  D --> H[Durable Handheld ACK witness]
```

The baseline establishes separate control/effect resources, immutable batch
spool, separate admission and outcome waiting, frozen evidence and disposable
Preview. It uses schema-3 physical recording and predecessor materialization;
that layout is historical. It is not the current append-chunk system.

### 0.5.0 — current candidate, root custody and v4 storage

```mermaid
flowchart TB
  subgraph Prior[0.4.0 baseline]
    P[Host authorization / progress] --> V3[Schema-3 journal and objects]
  end
  subgraph Now[0.5.0 candidate]
    A[Short SQL authorization] --> G[Single-use root gate admission]
    G --> C[SQL-free v4 chunk barrier]
    C --> B[Short exact receipt projection]
    C --> H[Exact verified sibling predecessor ranges]
    Q[Pure gate / ledger / control] --> G
    Q --> M[Quiescent maintenance and pins]
  end
  Prior -. current authority and storage refinement .-> Now
```

The earlier 0.5.0 QC findings remain relevant to Store's injected control
admission functions (no host GenServer message protocol inside Store), scoped
schema migration locks, immutable read proof, Handheld custodian, finalizer
retirement and ticket CAS. The final supplied commit additionally extracts
root pure policy and cohesive Store authority/effects/attempts/settlement
helpers, enforces SQL-free physical work and adopts exact v4 chunk ranges.
Playback has bounded manifest/index transfer and root accounting. The
historical review's aggregate source-line totals and conclusions about
unchanged process count are not evidence for this later snapshot.

## Verification and remaining evidence

The design intentionally makes uncertainty explicit rather than freeing
capacity on process disappearance. It does not assert that new source code
has passed qualification. Important developer review areas are the true
lifetime of Handheld lock custody, actual writer transfer cleanup, separate
SQL and physical deadlines, stale measurement vs capacity decisions, two
independent proof obligations for finalizer jobs, atomic Preview ticket/wake
replacement and real peer close. PostgreSQL backend resident-memory evidence
for the maximum legal fixture remains incomplete; a transfer cap is not a
backend RSS cap. Check the exact candidate archive/lock/installed inventory,
physical fault lanes, current-format independent vectors, native and browser
receivers and the two clean long soaks. See [resource qualification](resource_qualification.md),
[media verification](media_verification.md) and the
[coordinated release manual](releasing_exam.md). Guest interruption is not proof
of physical host power-cut behavior. Software results do not establish
physical sensor fidelity or clinical intended-use qualification.
