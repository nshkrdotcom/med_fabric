# Med Fabric Reference Acquisition Specification

**Version:** 0.4.0 (As-Built Baseline)

**Baseline Commits:** Med Fabric `566d2d864d03b63bf0af1ba65dd98fd3b723f342` · MedEx `8a856a24829f6a0fc93cb9fed20912f0751a4056`

---

## 1. Purpose and Scope

Med Fabric is an executable reference host demonstrating how an application uses MedEx to acquire, transport, persist, recover, and review waveform and measurement evidence. It makes the boundaries between live production, volatile acceptance, durable storage, session authorization, clinical selection, and optional live presentation explicit and observable.

The primary workload is a continuous 48 kHz mono audio stream framed in 20 ms intervals (50 frames/s), transported under bounded credit, and committed to storage in approximately 250 ms groups—referred to throughout this specification as the **20/50/250** profile. Med Fabric pairs this stream with a lower-rate independent ECG stream, a browser microphone source without persistent local storage, and discrete pulse-oximetry (PLX) measurement events.

Unlike a simple WebSocket recording prototype, Med Fabric intentionally exposes distinct failure domains rather than collapsing *sent*, *received*, *accepted*, *durable*, and *reviewable* into a single state. Applications embedding MedEx do not need to replicate Med Fabric's database, browser client, control plane, FHIR integration, or preview service; each component exists here to illustrate and verify a specific boundary.

### 1.1 Normative Conventions

* **MUST**, **MUST NOT**, **SHOULD**, and **MAY** specify contractual requirements for the reference acquisition mechanism.
* **Baseline** identifies a concrete limit, default, or behavior implemented in the 0.4.0 codebase.
* **Model** denotes analytical calculations derived from stated assumptions rather than empirical benchmarks.
* **Qualification** identifies verification evidence required from a test or release execution.
* **Open** marks an intentionally deferred architectural or deployment decision.

MedEx remains authoritative for low-level wire framing, binary journal formats, and canonical JSON encoding. This specification defines how Med Fabric composes those primitives into an end-to-end acquisition host.

### 1.2 Scope

**In scope:** acquisition identity, reference source behavior, frame and gap transport, local persistence, admission handshakes, credit accounting, MedEx writing and durability, database projection, receipt acknowledgement, reconnection, stream termination, manifest sealing, review boundaries, optional derived monitoring, resource bounds, failure semantics, and qualification procedures.

**Out of scope (governed by separate contracts):** complete RDP1 and PLX device protocols, MedEx binary journal layouts and canonical JSON rules, clinical decision transactions, FHIR mapping and delivery, Opus/RTC provider internals, deployment security hardening, and backup orchestration. Relevant implementation references appear in Section 16.

---

## 2. Reference Deployment and Non-Goals

### 2.1 Reference Topology

The reference system consists of five logical components:

* **Handheld:** An enrolled synthetic peripheral gateway running separate acoustic and ECG sources, a single durable spool namespace per acquisition, a control connection, independent waveform upload connections, and an optional derived acoustic monitor. A secondary profile exercises discrete PLX spot-check events.
* **Browser:** An authenticated patient web client capturing microphone input through a finite AudioWorklet buffer pool. It provides bounded volatile buffering rather than durable local persistence.
* **Exam:** The authenticated host service, backed by PostgreSQL and a locally owned POSIX evidence root. It governs acquisition authority, fenced writer attempts, receipt projections, manifest sealing, and authorized native review.
* **MedEx:** The independently embeddable SDK handling descriptor and cursor semantics, framing, receipts, bounded writer state, immutable chunk/journal storage, and verified reads. Exam runs MedEx writers in manual checkpoint mode.
* **Preview:** An optional, isolated service providing derived live presentation with no credentials or authority over the evidence path.

The target reference scenario is a supervised laboratory exam in which a simulated paired peripheral or browser produces data, a clinician-role user reviews the finalized artifact, and native evidence may be selected for downstream workflows. Handheld relies on local filesystem persistence, whereas Browser state is bound to the page lifecycle. Long-duration release soak tests execute on ext4 filesystems; those results do not characterize unselected handheld flash media.

### 2.2 Non-Goals

The 0.4.0 baseline does not provide or claim:

* Clinical diagnostic suitability, calibrated sensor accuracy, or a clinically validated missing-sample budget.
* Hard real-time control loops or guaranteed physical sensor stop deadlines.
* Continuous physical acquisition across device reboots or destroyed browser pages.
* Exactly-once delivery to external clinical systems.
* Multi-writer or multi-node failover.
* Indefinite offline recording.

Neither a live preview message, a SQL row, a transport hash, nor an open socket proves storage durability or clinical validity. An immutable technical artifact is eligible for authorized review, but it does not constitute a clinical decision.

### 2.3 Why Not Record Directly to a File?

Direct local file recording is sufficient for many MedEx integrations. Med Fabric introduces additional machinery specifically to demonstrate six distributed-systems properties:

1. Sources that can outlive individual network connections.
2. Verified remote durable prefixes.
3. Bounded retries with exact deduplication.
4. Rejection of stale session or writer authority.
5. Recoverable separation between filesystem effects and database transactions.
6. An immutable, digest-verified review boundary.

---

## 3. Architecture and Truth Model

```mermaid
flowchart LR
  P[Reference peripheral] --> H[Handheld producer]
  H --> S[Durable source spool]
  S --> U[Bounded uploader]
  B[Browser microphone] --> W[Finite worklet buffer pool]
  W --> U2[Bounded browser sender]
  U --> I[Exam socket & credit]
  U2 --> I
  I --> G[Ingress authority & effect gate]
  G --> X[MedEx stream writer]
  X --> J[Immutable chunks & journal]
  G --> DB[PostgreSQL receipt projection]
  J --> M[Verified terminal index & manifest]
  DB --> M
  M --> R[Authorized native review]
  I -. bound durable reply .-> U
  I -. bound durable reply .-> U2
  S -. optional derived offer .-> V[Monitor & isolated Preview]

```

### 3.1 Five Acquisition Cursors

For each logical stream and source epoch, a cursor position is an **exclusive** coordinate pair `(next_sequence, next_sample)`. A frame starting at sequence `q` and sample `n` with `k` samples ends at `(q + 1, n + k)`.

| Symbol | Meaning | Authoritative Owner |
| --- | --- | --- |
| `P` | Produced source prefix (Handheld exposes its locally committed spool watermark; Browser holds volatile coordinates) | Source |
| `S` | Planned sent prefix for a specific upload connection | Sender |
| `A` | Accepted prefix held in an active writer (may be volatile) | MedEx writer |
| `D` | Verified committed journal prefix on disk | MedEx storage |
| `K` | Last durable prefix proven and acknowledged by the source | Source ACK state |

On a healthy active connection carrying contiguous evidence, cursors follow the conceptual order `K <= D <= A <= S <= P`. Because observations across processes are asynchronous rather than atomic snapshots, a reconnecting sender must always reconcile against the authenticated recovered prefix before resetting `S`. Known gaps may advance `next_sample` without advancing `next_sequence`; callers MUST NOT infer equality or coverage from sequence deltas alone.

PostgreSQL stores a **projection** of verified durable receipts. Because a database transaction can fail after a filesystem commit succeeds, the journal (`D`) may legitimately lead the database projection. The projection MUST NOT lead the verified journal. Recovery always reconciles against verified bytes on disk rather than optimistic SQL counters.

### 3.2 Authority and Identity

An **acquisition** binds an encounter, source principal, profile, source/gateway boot identity, and immutable descriptor set. A **stream** binds modality, source epoch, descriptor reference, and stream identity. Each upload attempt establishes a fresh connection identity, authority generation, writer fence, and journal identity.

The baseline stream binding tuple consists of exactly seven elements:

```text
(acquisition, profile, generation, connection, stream, fence, journal_id)

```

Acquisition-level control bindings omit `stream`, `fence`, and `journal_id`; authority leases are tracked separately. Descriptors bind encoding, channel order, units and calibration status, rational sample rate, clock identity, processing provenance, and capabilities. Numeric MEX1 stream handles are transport indices, not authority tokens. Baseline handle assignments are `audio = 1`, `ECG = 2`, and `monitor = 3`.

External control counters serialize as canonical decimal strings; the browser represents them with `BigInt`. While MedEx supports unsigned 64-bit coordinates, Exam's persisted storage model enforces signed 64-bit bounds. Hosts MUST enforce the narrower applicable limit. A device reset or new source epoch MUST NOT masquerade as a continuation of an earlier clock or fill elapsed time with fabricated samples.

---

## 4. Reference Operating Profile: 20/50/250

### 4.1 Nominal Source and Transport Parameters

| Parameter | Reference Audio | Reference ECG |
| --- | --- | --- |
| Modality | Diagnostic audio (synthetic / browser mic) | Synthetic ECG |
| Encoding | Mono signed 16-bit LE (`s16le`) | Mono signed 16-bit LE (`s16le`) |
| Nominal sample rate | 48,000 Hz | 250 Hz |
| Full frame length | 960 samples (20 ms) | 25 samples (100 ms) |
| Nominal frame rate | 50 frames/s | 10 frames/s |
| Payload size (full frame) | 1,920 bytes | 50 bytes |
| MEX1 header size | 48 bytes | 48 bytes |
| Encoded frame size | 1,968 bytes | 98 bytes |
| Handheld local batch size | Up to 5 frames (~100 ms) | 1 frame (100 ms) |
| Watermark file cadence | Every 50 sequence steps (~1 s) | Every 10 sequence steps (~1 s) |
| Negotiated credit ceiling | 15 records, 262,144 encoded bytes | 15 records, 262,144 encoded bytes |
| Exam checkpoint timer | 250 ms from first unscheduled accepted record | Same |
| MedEx writer limits (Exam) | Manual timer; 16 pending frames / 262,144 payload bytes | Same |

In **20/50/250**, `50` denotes frames per second, not a 50 ms flush interval. ECG's 250 Hz sample rate is coincidental and independent of the 250 ms checkpoint timer. The source watermark cadence (~1 s at nominal rates) aids recovery but is not the sole persistence barrier.

These figures describe the default fixture. Both MedEx and alternate Handheld fixtures support arbitrary valid descriptors—including rational sample rates such as `30000/1001`, two-channel `s24le`, and four-sample frames. All implementations MUST derive payload sizing and timing from the active descriptor rather than hard-coding audio defaults.

### 4.2 Timing Domains

| Domain | Baseline Behavior | Explicit Non-Guarantee |
| --- | --- | --- |
| Source framing | 960 audio samples / 25 ECG samples per standard frame | Exact OS scheduling at every frame boundary |
| Handheld batching | Flush on batch limit, gap, watermark stride, final boundary, or stop | Batch completion within 100 ms |
| Exam checkpoint timer | Arm 250 ms timer on volatile acceptance when no timer is active | Remote durable ACK within 250 ms of capture or send |
| Handheld explicit checkpoint | Requested when idle with outstanding credit and no checkpoint in flight if source stopped or >= 200 ms since last request/init | Continuous 200 ms periodic polling |
| Handheld reply wait | Up to 250 ms with outstanding credit; 10 ms otherwise | Bounded network RTT |
| Browser checkpointing | Relies on Exam timer during streaming; explicit checkpoint on final drain | Timely timer firing in backgrounded or suspended tabs |
| Session authority | Up to 30 s lease; 30 min max acquisition lifetime; clients track expiry from request start | Hard physical sensor stop within 30 s |
| Handheld control loop | 100 ms sleep per iteration; clock probe every 5th capturing iteration | Exact 100 ms polling or 500 ms probe cadence |
| Browser control loop | 10 s heartbeat interval | Real-time remote stop responsiveness |

Timer arming, queuing, disk syncs, SQL transactions, network transport, and client receipt persistence all contribute independent latency. The 0.4.0 baseline provides no hard deadline for capture-to-durable or capture-to-review latency.

### 4.3 Checkpoint Timer Behavior

`AcquisitionSocket.arm/1` schedules a zero-delay checkpoint timer **only when no timer is currently armed and remaining frame credit is already zero**. If a 250 ms timer was armed by an earlier volatile acceptance, filling all 15 credit slots does not reschedule or shorten that timer. Exhausting the byte credit window does not independently trigger a zero-delay timer either. Consequently, the host does *not* implement "flush at 250 ms or immediately upon filling credit." Note also that the 15-slot transport window is one frame smaller than the MedEx writer's 16-frame pending threshold.

Explicit client checkpoint requests provide the secondary flush trigger: Handheld sends them when the uploader cannot otherwise advance, while Browser relies on the host timer until final drain.

---

## 5. Source Production and Retention

### 5.1 Handheld Source

The synthetic RDP1 peripheral advertises device capabilities, independent boot identity, sequence numbers, starting samples, and clock ticks. Handheld derives stream descriptors from these capabilities, validates packet identity, and converts payloads to MEX1 frames. Nominal timestamps are computed from sample coordinates, rational sample rates, synthetic origin, and simulated clock drift (+35 ppm audio, −40 ppm ECG).

Handheld MUST isolate cursor, descriptor, uploader, receipt, and terminal state between audio and ECG streams. Because both producers share a single local spool GenServer and filesystem, logical stream independence does not imply isolated disk I/O latency, fault containment, or storage capacity. Production remains logically decoupled from network connectivity until an explicit stop, reset, resource exhaustion, or unrecoverable error occurs.

Normal batches hold up to five records. After a local batch commits to the spool, the producer MAY offer derived audio to the optional monitor. A monitor offer MUST NOT precede spool commit or block raw acquisition.

### 5.2 Durable Spool

The Handheld spool enforces single-owner access via an OS file lock. The baseline requires namespace schema `mf_handheld.spool` revision `2` and refuses to initialize over a nonempty incompatible directory. Source identity and immutable stream descriptors are persisted on disk. Each record is stored under its logical stream as `<sequence>-<first_sample>.rec`, prefixed with a 32-byte SHA-256 digest followed by the exact MEX1 frame or canonical gap bytes. Including `first_sample` in the filename is required to accommodate sample-only gaps.

Local persistence executes in five steps:

1. Validate the batch and each record against the active descriptor, cursor, and remaining capacity.
2. Write each record to a staging file, `fsync` the file, and atomically link/install it at its final name without overwriting conflicting bytes.
3. `fsync` the stream directory once for all newly installed records (including any valid prefix installed before a mid-batch refusal).
4. Expose the updated committed watermark to the uploader and return either batch success or a partial-prefix refusal.
5. Periodically persist `source.json` atomically, and write the exact terminal watermark on stop. On restart, recovery reconstructs the contiguous installed prefix directly from verified records and the last durable ACK even if `source.json` lags behind.

Spool reply timeouts or lost messages MUST be treated as uncertain effects. Startup recovery validates record digests, reconstructs the contiguous installed prefix, syncs recovered filenames, ignores uncommitted staging remnants, and refuses gaps or conflicting metadata. Five-record batches are not atomic transactions; a crash mid-batch may leave a valid committed prefix.

The default logical spool budget is 67,108,864 bytes (64 MiB), configurable up to 536,870,912 bytes (512 MiB), with a shared ceiling of 100,000 retained records across streams. These logical ceilings do not pre-allocate filesystem space; physical `ENOSPC` or sync failures are handled distinctly. On capacity refusal, Handheld preserves existing records and halts production at the verified local tail with an explicit interruption (such as `spool_full`). Unacknowledged records MUST NOT be silently evicted.

### 5.3 Browser Source

An authenticated browser creates a page-bound acquisition via `POST /encounters/:encounter_id/acquisitions/browser` using a bounded page identity and an idempotent creation request ID. The client reports actual microphone and `AudioContext` provenance—sample rate, channel configuration, and resampling method—without asserting hardware calibration.

The AudioWorklet manages a fixed pool of 30 transferable 1,968-byte buffers shared across audio assembly, worker-to-main messages, main-thread queues, and in-flight frames. Audio is captured as 48 kHz mono `s16le`, using continuous integer-phase linear resampling when the hardware rate differs. The worklet emits full 960-sample frames plus the exact short terminal frame; it MUST NOT zero-pad a short tail.

The browser sender holds each buffer until a fully validated durable receipt covers it. Active transport bounds are 15 outstanding operations, 262,144 encoded credit bytes, and a 29,520-byte WebSocket send-queue budget (`15 × 1,968`). The fixed 30-buffer pool—not the TCP send buffer—caps retained frame memory.

If the buffer pool is exhausted, the worklet signals overflow and counts the lost output-sample interval. The main thread halts production, drains retained frames, and emits an explicit sample-only gap if the tail boundary is known. If a page stalls or terminates unexpectedly, the server preserves the verified durable prefix as interrupted and leaves unknown loss explicitly unknown. No IndexedDB spool or cross-reload persistence is provided. Same-page reconnection requires retained continuity, fresh authorization, and exact prefix verification; a new page creates a new acquisition or epoch.

---

## 6. Transport and Admission

### 6.1 Protocol Baseline

Med Fabric 0.4.0 uses acquisition/control API revision **2**, binary **MEX1 version 1** frames, strict JSON control messages, and authenticated WebSockets. Handheld opens one control socket plus one dedicated socket per waveform stream; Browser multiplexes `hello` and `open_stream` over its authenticated stream socket. Optional monitoring uses a separate path.

**MEX1 Binary Header (48 bytes, big-endian metadata; payload encoding is descriptor-defined):**

| Offset | Length (Bytes) | Field / Value |
| --- | --- | --- |
| 0 | 4 | ASCII magic `MEX1` |
| 4 | 1 | Version (`1`) |
| 5 | 1 | Reserved (`0`) |
| 6 | 2 | Header length (`48`) |
| 8 | 4 | Stream handle |
| 12 | 4 | Source epoch |
| 16 | 4 | Config epoch (`0xffffffff` = unknown) |
| 20 | 8 | Sequence number |
| 28 | 8 | First sample index |
| 36 | 4 | Sample count |
| 40 | 4 | Payload byte length |
| 44 | 4 | Reserved (`0`) |
| 48 | Variable | Sample payload bytes |

Protocol limits allow up to 65,536 payload bytes per frame, 65,584 bytes per WebSocket binary message, and 16,384 bytes per JSON control message; individual descriptors may enforce tighter bounds. Receivers MUST verify the stream handle, source epoch, sample count, byte length, and cursor progression before writing. Valid wire framing alone never authorizes evidence admission.

### 6.2 Admission Handshake

1. **Authenticate:** Verify device enrollment or browser session credentials and resolve the acquisition, encounter, source boot, and profile. Browser identity MUST match the server-allocated page-bound acquisition.
2. **`hello`:** Client declares API revision, identity, descriptors, and optional credit preferences. Server replies `admitted` with a fresh authority generation, connection ID, lease, remaining lifetime, negotiated credit bounds, and stream handles.
3. **`open_stream`:** Client specifies stream identity, descriptor digest, active lease, and binding. Exam verifies current authority, acquires the stream effect gate, retires and quiesces any prior writer, validates the prior journal prefix, and reserves a newly fenced writer if needed.
4. **Starting state:** Server returns a fully durable starting `receipt`, effective credit bounds, and predecessor handoff proof when applicable. If the stream is already terminal, the server returns `stream_finished` with its verified index digest and terminal kind rather than reopening for writes.
5. **Client activation:** Client validates the binding, strict receipt, descriptor, and local retained coverage before activating its credit ledger. It MUST NOT transmit against a receipt it cannot reconcile locally.

Possessing a prior receipt does not grant authority to a new connection. Each new generation invalidates earlier bindings, and stream fences isolate writer attempts. Exam checks authority both during protected admission and before sending replies. Because in-flight replies represent historical facts and may arrive after revocation, clients MUST reject replies bound to obsolete incarnations.

### 6.3 Source Record Operations

| Operation | Operation ID & Digest | Credit Charge | Semantic Effect |
| --- | --- | --- | --- |
| Binary frame | `frame-<sequence>-<first_sample>`; SHA-256 of encoded MEX1 bytes | 1 slot + encoded MEX1 bytes | Advances sequence by 1 and sample by `sample_count` |
| `gap` | `gap-<id>`; SHA-256 of canonical gap fields | 1 slot + encoded JSON bytes | Advances to explicitly witnessed `(next_sequence, end)` (may be sample-only) |
| `checkpoint` | Client op ID or server `checkpoint-...` ID | None | Requests writer commit of pending records |
| `finish` | Client op ID | None | Seals an already durably covered terminal cursor |
| `finish_acquisition` | Client op ID | None | Freezes, settles, and promotes the acquisition manifest |

A `gap` payload contains exactly seven fields: `id`, `first`, `end`, `first_sequence`, `next_sequence`, `irreversible`, and `cause` (with all four coordinates encoded as canonical decimal strings). Sources MUST only emit gaps for explicitly witnessed missing intervals; holes MUST NOT be masked with synthetic PCM or guessed coordinates. Exact replay of an outstanding operation is idempotent and incurs no additional credit charge; conflicting replay triggers refusal or writer-level quarantine.

---

## 7. Credit Mechanism

### 7.1 Resource Accounting

MedEx `Wire.Credit` scopes flow control to a single authenticated stream connection. Negotiated bounds are 1–15 slots and 1–262,144 encoded bytes, capped by the minimum proposed by client and server. Each tracked operation records its ID, content fingerprint, encoded byte size, and exclusive ending `(sequence, sample)`. For the set of currently charged operations `O`, both endpoints MUST maintain:

$$0 \le |O| \le \text{negotiated\_slots}$$

$$0 \le \sum_{op \in O} op.\text{encoded\_bytes} \le \text{negotiated\_bytes}$$

Both frames and gaps occupy one slot. Note the distinction between budgets: transport credit measures **encoded wire bytes**, whereas MedEx writer pending limits measure **raw payload bytes**.

Endpoints reserve credit prior to transmission or admission. Retransmitting an identical in-flight operation costs zero extra credit. Conflicting operation IDs or credit exhaustion are refused; a known pre-commit refusal releases the credit charge without deleting source data. An unknown effect invalidates the connection's ledger and mandates reconnection and prefix reconciliation rather than blind retry.

### 7.2 Receipt and Credit Release

Senders MUST NOT release credit or discard local source bytes upon socket write, volatile `accepted` replies, or SQL transport logging. Credit releases only upon receiving a fully durable receipt covering both exclusive ending coordinates of the operation. Handheld persists the proven ACK to disk before reclaiming spool files; Browser returns buffers to the worklet only after full receipt and local-prefix validation. Duplicate or obsolete-incarnation replies MUST NOT double-release credit.

`Wire.Credit` tracks accounting invariants only; callers remain responsible for verifying authority bindings, contiguous local coverage, and reclamation eligibility.

### 7.3 Worked Audio Window (Model)

Under the nominal 20/50/250 audio profile, a full 15-slot credit window represents:

* **Duration:** `15 × 20 ms = 300 ms` of audio
* **Payload size:** `15 × 1,920 B = 28,800 bytes`
* **Encoded wire size:** `15 × 1,968 B = 29,520 bytes`

A 250 ms interval spans 12.5 nominal frame periods (12 or 13 complete frames depending on phase). Because the host timer arms on the first unscheduled acceptance, actual committed batches vary with arrival timing rather than staying fixed in size.

```text
Illustrative stall-free timeline (not a scheduling guarantee)

source:       F0   F1   F2   ...   F12  F13  F14  ...
              |    |    |         |    |    |
              0   20   40       240  260  280 ms
host:         accepted ... [250 ms timer fires]
writer:                         [commit chunk + journal sync]
projection:                        [SQL transaction commit]
source ACK:                           [bound durable reply]
credit:       charges accumulate; only durable coverage releases them

```

If no durable reply arrives for 300 ms during continuous 50 fps capture, the 15-slot window saturates. Under a simplified saturated-window model where window size is `W` and effective durable release cycle is `T`, sustainable throughput is `W / T`:

* `T = 250 ms`: `15 / 0.25 = 60 fps` (20% headroom above 50 fps)
* `T = 300 ms`: `15 / 0.30 = 50 fps` (zero catch-up headroom)
* `T = 400 ms`: `15 / 0.40 = 37.5 fps` (sustained backlog growth)

This model omits partial releases, spool catch-up bursts, and scheduling overlap, illustrating that 250 ms is a batching policy rather than a throughput or loss-interval guarantee.

---

## 8. Protected Writer and Remote Durability

### 8.1 Ownership and Admission

Exam enforces a single ingress owner per logical stream, guarded by a root effect gate and a fenced MedEx writer. Storage effects are admitted only under active acquisition authority, matching stream identity, legal lifecycle phase, active connection, and exact writer fence. The effect gate precedes the SQL-scoped transaction and remains held across uncertain writer activity until quiescence and recovery complete. Process exits or call timeouts alone do not prove that underlying filesystem operations finished.

The MedEx writer accepts mutations exclusively from its registered owner with a matching fence and explicit call timeout. Exam selects `checkpoint_ms: :manual` so autonomous background timers cannot mutate storage outside the protected ingress gate.

### 8.2 Writer Commit Behavior in Manual Mode

In MedEx 0.4.0, manual mode disables the autonomous checkpoint timer, **not implicit flushes**. A `push` call may commit pending frames—or the newly accumulated group—under five conditions:

1. Incoming payload bytes would exceed the pending byte limit, pending frame count is already at its limit, or the configuration epoch changes (flushes existing pending frames before admitting the new frame).
2. Adding the new frame exactly reaches the pending frame count or pending byte limit (flushes the resulting group).
3. A `gap` arrives (flushes pending frames first, then commits the gap independently).
4. A conflicting duplicate triggers conflict/terminal handling.
5. `finish` or `interrupt` drains pending data and seals the stream (Exam additionally enforces prior full durable coverage before admitting `finish`).

Accordingly, `push` may return a volatile receipt, a fully durable receipt, a known refusal, or an uncertain outcome. Even a volatile `accepted` receipt can carry an advanced durable prefix if an implicit flush occurred. Exam projects every observed durable prefix regardless of whether the outer reply is `accepted` or `durable`, while clients retain credit until a fully durable reply covers the operation.

### 8.3 Record Processing Path

For each admitted frame or gap, the socket reserves credit and delegates to protected ingress. Ingress validates the record, executes the MedEx writer call inside a protected SQL transaction, verifies and projects the returned durable prefix, and—for frames—records raw transport provenance (`S.transport`) in the same transaction. SQL provenance supplements observability and MUST NOT replace verification of stored bytes.

* **Volatile result:** Socket replies `accepted` (with receipt and matching fingerprint) and arms the 250 ms timer if none is active.
* **Fully durable result:** Socket advances its credit ledger and replies `durable`. (An already armed timer is not necessarily canceled and may later fire as a no-op checkpoint.)
* **Explicit or timer checkpoint:** Ingress checks authority and phase, invokes `StreamWriter.checkpoint`, projects the verified durable receipt in SQL, cancels any armed timer on explicit checkpoint success, and emits a bound durable reply. Empty checkpoints need not advance the journal generation.

### 8.4 File and Journal Commit Order

A grouped waveform commit writes an immutable chunk file for a contiguous compatible batch, syncs the chunk and its parent directory, and only then appends and syncs the hash-chained journal record. Gaps commit metadata without fabricating payload chunks.

The end-to-end durability order is:

```text
Source spool commit (or bounded browser buffer ownership)
  -> Authenticated admission & MedEx acceptance
  -> Immutable chunk install + file/parent fsync
  -> Journal append + fsync  [authoritative durable prefix D]
  -> PostgreSQL durable projection commit
  -> Pre-reply authority check + bound durable reply
  -> Client validation of binding, receipt, and local coverage
  -> Handheld atomic ACK write + fsync  [authoritative ACK K]
  -> Handheld covered record deletion + directory fsync

```

Browser skips persistent ACK and disk reclamation, returning validated buffers directly to the AudioWorklet pool. If a journal commit succeeds before a SQL transaction fails, the committed bytes remain authoritative; Exam emits no durable reply for the uncertain SQL failure and reconciles the database against the verified journal after quiescence. File and directory `fsync` barriers assume a conforming OS and storage stack; they do not guarantee durability on hardware that ignores flush semantics.

### 8.5 MedEx Writer Resource Envelope

Default and maximum `RecordingLimits` enforced by MedEx 0.4.0 (Exam overrides only `checkpoint_ms: :manual` during ordinary acquisition):

| Resource | Limit |
| --- | --- |
| Pending frames | 16 |
| Pending payload bytes | 262,144 |
| Standalone checkpoint timer | 250 ms |
| Represented source duration | 1,800 s (30 min) |
| Total artifact bytes | 536,870,912 (512 MiB) |
| Total frames | 1,000,000 |
| Total spans | 100,000 |
| Journal generations | 100,000 |
| Journal bytes | 268,435,456 (256 MiB) |
| Predecessor chain depth | 32 |

All limits apply simultaneously. MedEx reserves sufficient headroom for pending commits and terminal metadata before admitting new records. Represented duration tracks source-coordinate time rather than wall-clock or lease time.

---

## 9. Receipt Contract and Reclamation

### 9.1 Receipt Structure

A MedEx receipt contains exactly 11 fields, with counters transmitted as canonical decimal strings:

```text
stream_id, source_epoch, descriptor_ref, fence, journal_id,
journal_generation, journal_digest,
accepted_sequence, accepted_sample,
durable_sequence, durable_sample

```

Structural validity requires `accepted_sequence >= durable_sequence` and `accepted_sample >= durable_sample`. `Receipt.durable?` holds when both accepted and durable coordinate pairs are equal. Structural parsing confirms format only; trust requires authenticated connection bindings, monotonic progression checks, and local coverage verification. `durable_prefix` normalizes volatile fields away, while MedEx's progression rules distinguish multi-commit observations, exact committed successors, and verified predecessor handoffs.

### 9.2 Receipt Verification and Reclamation Algorithm

Upon receiving a receipt within an active stream incarnation, the client executes six steps in order:

1. **Binding & lifetime check:** Verify the connection binding, remaining authority lifetime, and operation association (or permitted historical exact-prefix reply).
2. **Identity match:** Parse the receipt and confirm matching `stream_id`, `descriptor_ref`, `source_epoch`, `fence`, and `journal_id`.
3. **Durability & monotonicity:** Require full durability (`Receipt.durable?`) before releasing credit or reclaiming storage. Confirm monotonic `journal_generation` and coordinates relative to the prior receipt; identical generations MUST agree exactly on the normalized durable prefix, and advancing generations MUST exhibit valid digest progression.
4. **Local coverage proof:** Verify the proposed durable coordinate does not exceed `S` (except during opening reconciliation against locally retained records). Walk retained local records—including known gaps—in strict source order, validating content digests where applicable, and confirm that both ending coordinates match the receipt exactly.
5. **Atomic ownership release:** Only after steps 1–4 succeed may local state mutate. Handheld atomically writes and syncs `ack.json` (binding + strict receipt) along with its directory, then unlinks covered `.rec` files and syncs the stream directory. Browser drops covered pending entries and returns buffers to the worklet if still recording.
6. **Credit release:** Release credit for covered operations while retaining all uncovered records. Malformed, foreign, regressed, conflicting, volatile, or uncovered receipts MUST be rejected or reconciled without destructive local mutation.

On Handheld, `ack.json` authorizes reclamation across restarts. If a crash interrupts deletion after `ack.json` commits, startup performs a bounded sweep to remove remaining covered files. Steady-state advancing ACKs inspect only newly covered records rather than rescanning the full backlog (tracked via `reclamation_visits`).

### 9.3 Reconnect and Predecessor Handoff

A disconnect invalidates the connection's binding and credit ledger without invalidating source evidence. On reconnect, Exam retires and quiesces prior writer effects, verifies the predecessor journal on disk, and imports the verified prefix into a new fenced writer.

The server supplies an authenticated handoff linking the predecessor receipt, successor receipt, and imported prefix. The client checks progression against its last known receipt (including the case where no prior ACK was ever persisted on Handheld), validates the handoff, and proves coverage over newly covered retained local records before updating `ack.json`. Clients reject generation rollbacks or missing predecessor proofs.

Once the opening prefix is accepted, the sender resets `S` to the durable exclusive cursor and replays only the remaining retained suffix. Exact replay never appends duplicate evidence. After a physical peripheral reset, a new Handheld process halts the prior stream at its verified local tail with reason `source_reset` rather than synthesizing missing intervals.

---

## 10. End-of-Acquisition Protocol

### 10.1 Stop and Stream Drain

Stopping local capture and finishing a remote stream are distinct phases. The source halts production, determines its exact final `(sequence, sample)`, flushes any short terminal frame, and records any known missing interval as an explicit gap. Unknown tail losses remain interruptions rather than fabricated gaps.

* **Handheld** persists its exact terminal watermark to `source.json` and continues uploading—issuing explicit checkpoint requests as needed—until `S == P`, outstanding credit is zero, and `K` equals the terminal cursor.
* **Browser** stops media tracks, waits up to 5 s for the worklet's stopped report, and drains retained frames and any explicit loss gap within a 35 s final-drain deadline. Timeout or failure leaves the verified prefix recorded as interrupted rather than complete.

Only after full durable drain does the client issue `finish` declaring the exact exclusive terminal cursor and any interruption reason. Exam verifies zero outstanding credit and exact durable cursor equality, refusing premature calls with `durable_drain_required`. Finished streams reject subsequent writes and return a durable terminal receipt, terminal kind, and verified index digest. Lost `finish` replies reconcile cleanly on reconnect via `stream_finished`.

### 10.2 Acquisition Manifest

Finishing individual streams does not seal the acquisition. `finish_acquisition` executes synchronously in 0.4.0 through the following sequence:

1. Freeze acquisition inputs and authority generation in PostgreSQL.
2. Quiesce all stream effect gates, settle active writer attempts, and verify frozen stream evidence.
3. Construct canonical `medfabric.acquisition-manifest.v2` (capped at 16,777,216 canonical bytes).
4. Stage exact manifest bytes and digest against the frozen snapshot.
5. Exclusively install the immutable manifest file on disk.
6. Promote the installed manifest in PostgreSQL.

The manifest captures acquisition, encounter, profile, principal, site, and boot metadata; frozen generation; descriptors and verified stream evidence; clock observations; facts; discrete event inventories; technical defects; and a transport inventory digest/count (`basis: server_transport_observation`). Transport counts reflect server observations and do not override the canonical verified journal as the evidence basis. Interrupted stage/install/promote sequences must settle the exact staged snapshot; conflicting bytes are refused rather than overwritten.

If read-only recovery encounters a terminal journal record whose MedEx terminal index file is missing, it reports the condition without mutating storage. Only authorized terminal reconciliation under exclusive root ownership and quiescence may write the missing index.

### 10.3 Authorized Review

Review resolves the promoted manifest, verifies its exact digest against disk, and validates associated stream indices and evidence. Bounded segment reads and descriptor-derived WAV playback project directly from verified storage. Known gaps and interruptions remain explicitly surfaced; waveforms and derived monitors are never silently converted into clinical metrics. Clinician selection and downstream export execute outside the acquisition commit path.

---

## 11. Control Plane, Clocks, and Optional Branches

### 11.1 Authority Policy

Acquisition leases are renewable up to 30 s per grant within a 30-minute maximum acquisition lifetime. Clients calculate conservative local expiry deadlines from monotonic request start time plus the granted interval and ignore stale responses. Handheld runs control polling and clock probes on a dedicated loop separate from stream uploaders.

Authority revocation or replacement immediately blocks new obsolete admissions while permitting previously admitted gated effects to settle cleanly. Because network partitions, client suspension, and in-flight replies prevent hard real-time physical stops, cooperative stop commands remain best-effort. Monitor control commands (such as derived monitor gain) never modify raw source bytes; their identity, target, generation, fingerprint, and application coordinates are logged, and uncertain executions require readback or reconciliation rather than blind replay.

### 11.2 Clocks

Med Fabric treats source sample coordinates, peripheral tick clocks, host wall time, host monotonic time, and packet arrival time as distinct quantities. Paired acquisitions preserve separate peripheral boot identities alongside the gateway boot identity. Clock probes attach qualified offset mappings and uncertainty bounds without claiming cross-stream clinical synchronization tolerances. Browser captures explicitly mark unknown source clock quality alongside processing provenance.

### 11.3 Optional Monitor and Preview

After raw spool commit, Handheld may push derived audio into a bounded overwrite slot for optional monitoring. Monitor and isolated Preview services are explicitly lossy and expendable: they may stall, crash, restart, or remain absent without affecting raw evidence. Their queues, capability leases, and command state are strictly separate from acquisition credit and receipts, and Preview holds no evidence-root or database credentials. Live ECG updates occur after protected ingress/SQL handling and tolerate missing or replaced ETS state; because a frame may only be SDK-accepted at that moment, live display never proves disk durability. Separation between optional presentation and authoritative evidence is validated via fault injection (Section 15).

### 11.4 Discrete PLX Events

Pulse-oximetry spot checks travel over a dedicated canonical `MeasurementEvent` path rather than synthetic waveform records. Sources retain raw characteristic bytes, sparse metrics, status, measurement-time qualification, and availability timestamps. Event ACKs bind exact event identity and fingerprint to the authenticated control connection.

The source declares its final event inventory prior to upload; incomplete inventories remain pending across restarts. Once the server confirms an exact sealed inventory and the client persists that seal locally, the client may reclaim event files—even if individual earlier ACKs were lost. Waveform receipts never acknowledge event files, and the 20/50/250 credit model does not apply to PLX events.

---

## 12. Failure Semantics and State Model

Conceptual acquisition and stream lifecycle transitions:

```text
CREATED -> ADMITTED -> OPEN / STREAMING -> SOURCE_STOPPED
                              |                  |
                              |                  v
                              +--------------> DRAINING -> STREAM_TERMINAL
                              |                                   |
                              v                                   v
                        RECONCILE_REQUIRED                FROZEN / SETTLING
                              |                                   |
                 fresh binding, verified prefix                   v
                              +---> OPEN or TERMINAL     SEALED / REVIEWABLE

```

Interrupted, failed, and quarantined states remain distinct from clean completion. Endpoints MUST separate **known pre-commit refusals** (which safely release credit while preserving source bytes) from **unknown effects** (which mandate gate quiescence and verified-prefix recovery).

| Failure or Race Condition | Required Observable Behavior |
| --- | --- |
| Missing source packets with known later boundary | Emit explicit gap with witnessed coordinates; never fabricate samples |
| Source loss with unknown endpoint | Preserve verified prefix; mark tail interrupted/unknown |
| Crash during local spool staging | Recover only checksummed contiguous installed records; discard staging files |
| Spool capacity limit or `ENOSPC` | Preserve committed bytes; halt with explicit interruption/refusal; never claim uncommitted data durable |
| Writer crash after volatile `accepted` reply | Source retains frames, reconnects, verifies prefix, and replays exact suffix |
| Writer or SQL failure before journal commit | Emit no durable ACK; recover actual prefix from disk |
| Journal commit succeeds, SQL transaction fails | Journal leads projection; emit no ACK; reconcile SQL after quiescence |
| Durable reply lost in transit | Reconnect verifies existing durable prefix; client reclaims exactly once |
| Stale ACK from prior generation or connection | Ignored; never releases active credit or reclaims local data |
| Conflicting receipts at identical journal generation | Refuse immediately; preserve bytes for investigation |
| Replayed operation with differing ID or payload | Refuse or quarantine; never overwrite committed evidence |
| Crash after `ack.json` write during file unlink | Startup sweep idempotently removes remaining covered records |
| Incompatible spool schema, lock contention, or invalid root | Fail-stop on startup; never auto-reset namespace |
| Corrupt chunk, journal, index, or manifest | Refuse or quarantine; never silently truncate or fabricate repairs |
| Terminal journal record present, index file missing | Read-only recovery reports defect; authorized exclusive reconciliation writes index |
| Crash during manifest freeze/stage/install/promote | Recover exact staged bytes/digest or remain pending; never promote a divergent snapshot |
| Browser AudioWorklet buffer pool exhausted | Halt capture, drain retained frames, emit explicit loss gap if tail is known |
| Browser tab reload or crash | Preserve verified server prefix as interrupted; no claim of retained volatile buffers |
| Monitor or Preview stalls or crashes | Zero impact on raw source or durable evidence; derived queues stay bounded |
| Revocation or replacement races an active effect | Block obsolete new admissions; settle prior gated effects; clients drop stale replies |
| Backup restored without later irreversible effects | Block writable namespace until reconciled |

OS process-kill tests validate crash recovery against software boundaries but do not substitute for hardware power-cut qualification.

---

## 13. Reference Economics (Modeled)

### 13.1 Data Rates and Retention Capacity

Modeled nominal paired rates (excluding gaps, transport framing overhead beyond MEX1, control traffic, filesystem block allocation, and metadata):

| Metric | Audio | ECG | Paired Total |
| --- | --- | --- | --- |
| Frame rate (frames/s) | 50 | 10 | 60 |
| Raw payload rate (bytes/s) | 96,000 | 500 | 96,500 |
| MEX1 wire rate (bytes/s) | 98,400 | 980 | 99,380 |
| Spool record rate (+32 B digest/record, bytes/s) | 100,000 | 1,300 | 101,300 |
| Raw payload over 1,740 s (29 min) | 167,040,000 | 870,000 | 167,910,000 |

An empty 64 MiB logical spool (`67,108,864` bytes) with zero remote reclamation accommodates approximately `67,108,864 / 101,300 ≈ 662.5 s` (~11 minutes, ~39,750 records) at nominal paired rates. Real offline duration will be lower once gaps, metadata, filesystem block rounding, and existing data are accounted for. During connected operation, advancing ACKs continuously reclaim covered records so a 29-minute session need not reside locally.

On Browser, the 30-buffer AudioWorklet pool represents up to 600 ms of full-frame audio starting from an empty pool (covering assembly, queuing, and in-flight frames). The 15 transport credit slots (300 ms) draw from this same pool rather than adding separate capacity.

### 13.2 Local Device Sync Load

Under nominal paired rates with complete 5-frame audio batches and 1-frame ECG batches:

* **Per-record file syncs:** `60 / s`
* **Batch directory syncs:** `~20 / s` (10 audio + 10 ECG)
* **Watermark file + directory syncs:** `~4 / s` (2 streams × 1/s × 2 barriers)
* **Reclaiming ACK syncs:** `~3` per advancing reclaiming ACK (ACK file, ACK directory, deletion directory)

With `C` combined reclaiming ACKs per second across both streams, steady-state sync load models as `84 + 3C` syncs/s. At four checkpoints/reclamations per second per stream (`C = 8`), this reaches **108 syncs/s**. Because both streams share one serialized spool process, an average `fsync` latency of 10 ms would consume 1.08 s of serialized barrier time per second—demonstrating why real target storage must be measured before extrapolating throughput.

### 13.3 Remote Storage and SQL Load

Grouping commits near 250 ms reduces remote chunk installations and journal syncs compared to per-frame commits, but does not eliminate per-frame work. In 0.4.0, protected ingress still executes a per-frame SQL scope and transport provenance write, projects receipts, checks authority before replying, hashes payloads, and sends per-operation `accepted` replies. Explicit checkpoints and SDK implicit flushes also shift commit cadence away from a strict four commits/s/stream. Any future optimization that drops transport observations or alters control cadence represents a semantic policy change rather than a pure performance refactoring.

---

## 14. Reference Requirements and Deployment Boundaries

The following testable software requirements establish the 0.4.0 reference contract (distinct from clinical performance specifications):

| ID | Requirement | Verification Intent |
| --- | --- | --- |
| R-01 | Frames reflect declared sample rate, sample count, source order, and exact payload; terminal short frames are unpadded | Coordinate and hash equality across source, journal, and review |
| R-02 | At most one writable root, one fenced writer/effect owner per stream, and one OS-locked spool owner exist concurrently | Concurrent owner, replacement, and root-identity fault tests |
| R-03 | All source operations obey negotiated slot and encoded-byte bounds, including gaps and exact retries | Ledger unit tests, ingress overflow tests, and telemetry peaks |
| R-04 | Local source data persists until durable receipt proof and ACK persistence succeed; browser buffer return requires proof | Malformed, foreign, hybrid receipt and ACK/reclaim fault tests |
| R-05 | Volatile acceptance never authorizes reclamation; SQL projection never legitimately leads verified journal state | Accepted-before-durable crash and PostgreSQL failure barrier tests |
| R-06 | Checkpointing follows the 250 ms first-arm timer and explicit drain/wait rules without assuming hard deadlines | Separate tracing of timer eligibility, invocation, and completion |
| R-07 | Unknown effects enforce writer retirement, effect-gate quiescence, and verified prefix recovery | Writer stall, DB loss, replacement, and lost initial ACK tests |
| R-08 | Exact replay of retained source preserves contiguous durable evidence; conflicts refuse without fabricated repair | Replay, handoff, duplicate conflict, and corruption tests |
| R-09 | Known missing intervals appear as explicit gaps; unknown tails and resets remain interrupted | Source reset, buffer overflow, page crash, and gap inventory tests |
| R-10 | Stream finish requires exact durable drain; manifest promotion requires frozen verified evidence | Invalid terminal cursor, lost finish reply, and manifest stage/install/promote fault tests |
| R-11 | Monitor and Preview failures leave raw evidence unaffected | Monitor/Preview kill and stall tests comparing raw digests against Preview-off runs |
| R-12 | Native review serves immutable digest-bound evidence and preserves technical defects | Manifest/index/segment verification and negative review tests |
| R-13 | Resource refusals and authority expiration are truthful and bounded with no silent eviction or overwrite | Capacity, physical `ENOSPC`, lease/revocation, and schema mismatch tests |
| R-14 | Discrete PLX event durability and reclamation remain independent of waveform credit | PLX lost-ACK, restart, and partial-inventory tests |

### 14.1 Reference Policies vs. Deployment Requirements

| Dimension | 0.4.0 Reference Policy | Production / Clinical Requirement |
| --- | --- | --- |
| Unknown tail loss | No silent continuity; recover verified prefix | Must be specified per source and workflow |
| Known missing data | Explicit gap with witnessed coordinates | Tolerable duration and frequency unspecified |
| Capture-to-durable latency | 20/50/250 batching with bounded buffers; no hard bound | Must be measured and budgeted on target hardware |
| Stop / command latency | 30 s lease ceiling, control loops, derived monitor gain only | No clinical or physical safe-stop deadline defined |
| Cross-stream alignment | Independent clock identities and qualified offset mappings | Maximum allowable skew unspecified |
| Offline resilience | Bounded local spool or volatile browser pool; explicit halt | No operational offline SLA defined |

Reference defaults (such as the 250 ms timer, 30 s lease, or lab lag thresholds) MUST NOT be treated as validated clinical tolerances. Any production deployment must define its target hardware, storage medium, network profile, clinical workflow, and risk ownership independently.

---

## 15. Qualification and Measurement Plan

### 15.1 Verification Assets

| Verification Domain | Component | Asset Paths |
| --- | --- | --- |
| Credit, receipts, wire framing, cursors | MedEx | `core/med_core/test/credit_test.exs`, `receipt_progress_test.exs`, `control_wire_test.exs`, `wire_frame_v1_test.exs`, `stream_cursor_test.exs` |
| Writer limits, storage conformance, `ENOSPC` | MedEx | `core/med_capture/test/stream_writer_test.exs`, `storage_conformance_test.exs`, `storage_enospc_test.exs` |
| Ingress bounds and gap accounting | Med Fabric | `apps/exam/integration/ingress_bounds_test.exs` |
| Authority and phase predicates | Med Fabric | `apps/exam/test/acquisition_test.exs` |
| Spool receipts, partial prefix, restart, ownership, reclaim cost | Med Fabric | `apps/handheld/test/spool_receipt_test.exs` |
| Source, event, and receipt vector contracts | Med Fabric | `apps/handheld/test/source_test.exs`, `spool_event_test.exs`, `receipt_vectors_test.exs` |
| Browser pool, receipts, and recovery | Med Fabric | `apps/exam/test/browser_acquisition_test.mjs`, `browser_acquisition_recovery_test.mjs` |
| Native lab suites and fault injection | Med Fabric | `ops/handheld_acceptance.exs`, `ops/qc_native.sh`, `guides/failure_matrix.md` |
| Release and verification procedures | Med Fabric | `guides/releasing_exam.md`, `guides/handheld_demo.md`, `guides/media_verification.md` |

### 15.2 Qualification Procedure

Qualification proceeds from unit and storage conformance tests through end-to-end integration runs spanning Exam, PostgreSQL, Handheld, Browser, and isolated Preview over verified TLS using disposable namespaces and enrolled test identities. Every qualification run MUST archive exact commit and package identities, CLI invocations, runtime/compiler/native library versions, filesystem and volume metadata, sanitized logs, evidence hashes, receipt coordinates, timing traces, and any unresolved anomalies.

Full release qualification requires two clean **1,740-second ext4 soaks** (one with Preview disabled, one with isolated Preview active) alongside fault-injection phases. Default soak lab thresholds are 5,000 ms sampling interval, 10,000 ms warmup, 15,000 ms startup allowance, 2,000 ms lag budget, and a consecutive violation limit of 2. Release evidence requires the six packaged archives, two prepared Weld identities, external consumer verification, and byte-level validation detailed in `guides/releasing_exam.md`; PLX delivery verification requires the configured HAPI endpoint.

Representative diagnostic invocations (consult `guides/releasing_exam.md` for full artifact, TLS, run-directory, and volume arguments):

```sh
elixir ops/handheld_acceptance.exs --suite paired --preview off
elixir ops/handheld_acceptance.exs --suite checkpoint-recovery --preview off
elixir ops/handheld_acceptance.exs --suite browser-microphone --preview off
ops/qc_native.sh --suite soak --seconds 1740 --preview off --volume <ext4-volume> --artifacts <artifact-registry>
ops/qc_native.sh --suite soak --seconds 1740 --preview isolated --volume <ext4-volume> --artifacts <artifact-registry>

```

Never run fault-injection suites against production namespaces.

### 15.3 Recommended Measurement Harness

Before tuning timers, credit windows, or batch sizes, characterize baseline behavior with an instrumented harness correlating events by acquisition, stream, connection, fence, operation ID, and cursor. Measure durations with per-process monotonic clocks rather than comparing unsynchronized cross-host timestamps.

| Subsystem | Metrics to Capture |
| --- | --- |
| Source & Spool | Produced vs. locally durable counts/coordinates; batch sizes; file sync, directory sync, and ACK-write counts and latencies; producer queue depth; backlog and capacity refusals |
| Exam Socket | Encoded record sizes; outstanding slot/byte peaks; timer armed/due/handled timestamps; explicit vs. timer checkpoints; refusal and unknown-effect counts |
| MedEx Writer | Volatile vs. durable receipts; pending frame/payload peaks; implicit flush triggers; chunk sizes; object install and journal sync durations; generation advances |
| PostgreSQL | Statement and transaction counts/latencies by operation class; transport row counts; journal-vs-projection reconciliation events |
| Client | Durable reply RTT; credit hold times; ACK persist and reclaim durations; `reclamation_visits`; post-outage catch-up rate |
| Terminal & Review | Stop-to-durable-drain time; stream index verification; manifest freeze/stage/install/promote duration; review verification time |
| Optional Branches | Monitor and Preview resource peaks, injected faults, and byte-level raw equality against Preview-off baselines |

Report sample counts, maxima, and percentile distributions (`p50`, `p95`, `p99`), actual observed counts rather than modeled estimates, all gaps and interruptions, and both per-stream and aggregate rates.

---

## 16. Implementation Traceability

All paths below correspond to the 0.4.0 baseline commits (`Med Fabric 566d2d864d03b63bf0af1ba65dd98fd3b723f342`, `MedEx 8a856a24829f6a0fc93cb9fed20912f0751a4056`).

| Subsystem / Topic | Component | Primary Implementation Paths & Entry Points |
| --- | --- | --- |
| Descriptors, timing, batching, upload/drain | Med Fabric | `apps/handheld/lib/mf_handheld/paired.ex`, `apps/handheld/lib/mf_handheld/reference_peripheral.ex` |
| Local spool, receipts, reclamation | Med Fabric | `apps/handheld/lib/mf_handheld/spool.ex`, `apps/handheld/guides/spool_and_recovery.md` |
| Browser capture, resampling, receipts, drain | Med Fabric | `apps/exam/priv/static/acquisition.js`, `apps/exam/priv/static/acquisition_worklet.js`, `guides/browser_to_record.md` |
| Wire binding, credit, timer, reply authority | Med Fabric | `apps/exam/lib/mf_exam_web/acquisition_socket.ex` (`record`, `record_reply`, `arm`, `checkpoint`, `durable_reply`, `reply`) |
| Protected writer gate, SQL receipts & transport | Med Fabric | `apps/exam/lib/mf_exam/acquisition_ingress.ex` (`protected`, `open_reserved_writer`, `record_effect_receipt`, `protected_effect`) |
| Session authority & control loop | Med Fabric | `core/store/lib/mf_store/acquisition_sessions.ex`, `apps/handheld/lib/mf_handheld/session.ex` |
| Freeze, settle, manifest sealing, review | Med Fabric | `apps/exam/lib/mf_exam/acquisition_manifest.ex` |
| MEX1 framing, control schemas, credit ledger | MedEx | `core/med_core/lib/med_ex/wire/frame_v1.ex`, `core/med_core/lib/med_ex/wire/control.ex`, `core/med_core/lib/med_ex/wire/credit.ex` |
| Receipts, progression, handoff, cursors | MedEx | `core/med_core/lib/med_ex/receipt.ex`, `core/med_core/lib/med_ex/stream_cursor.ex` |
| Stream writer & resource limits | MedEx | `core/med_capture/lib/med_ex/stream_writer.ex` (`flush_before_frame?`, `stage_frame`, `accept_gap`, `arm_timer`, `end_recording`), `core/med_core/lib/med_ex/recording_limits.ex` |
| Immutable storage & recovery | MedEx | `core/med_capture/lib/med_ex/storage/file.ex`, `guides/durability_and_guarantees.md`, `guides/technical_contract.md` |
| Failure matrix, release & preview isolation | Med Fabric | `guides/failure_matrix.md`, `guides/releasing_exam.md`, `guides/preview_isolation.md` |

---

## 17. Open Design Decisions

The 0.4.0 baseline intentionally defers several architectural and operational choices until concrete deployment requirements and empirical measurements justify changes:

| Decision Area | 0.4.0 Baseline | Evidence Needed to Revise |
| --- | --- | --- |
| Product role | Laboratory reference host with independently embeddable SDK | Named production archetype, operational requirements, and accountable risk owner |
| Performance & clinical budgets | Fixed reference parameters; no validated clinical thresholds | Measured hardware/link cost curves and modality-specific clinical requirements |
| Transport provenance | Per-frame SQL transport records and manifest digest/count retained | Explicit audit-value assessment, measured SQL overhead, and acceptance of provenance tradeoff |
| Revocation & reply semantics | Protected admission and pre-reply authority checks; historical in-flight replies remain possible | Formal stop/authority requirement, measured overhead, and equivalent or revised safety proof |
| Writer push/flush semantics | Manual mode disables autonomous timer but retains implicit flushes | Explicit stage-only SDK contract paired with host and recovery conformance updates |
| Credit window ceiling | 15 slots per waveform stream | Measured backlog, commit/RTT distributions, memory impact, and bounded protocol revision |
| Full-credit timer policy | First armed 250 ms timer governs; no rearm upon credit saturation | Demonstrated latency or backpressure improvement backed by trigger-behavior tests |
| Spool concurrency & file layout | Single serialized owner, per-record file syncs, batched directory syncs | Measured device sync cost, capacity, and isolation bottlenecks on target storage |
| Manifest finalization | Synchronous freeze, settle, verify, stage, install, and promote | Measured finalization latency and a separately specified asynchronous lifecycle |

The 0.4.0 baseline serves as a concrete, measurable anchor against which any future protocol, storage, or lifecycle revisions can be evaluated.

---

## 18. End-to-End Behavioral Overview

In the 0.4.0 reference mechanism, a source generates 20 ms acoustic frames at 50 frames/s and retains ownership under explicit capacity bounds—either in an OS-locked durable local spool (Handheld) or a fixed AudioWorklet buffer pool (Browser). Exam may accept frames speculatively under bounded credit, commits compatible groups on a ~250 ms policy through a fenced MedEx writer, projects verified durability into PostgreSQL, and returns bound receipts proving the actual durable prefix on disk. Only after validating that proof—and, on Handheld, durably persisting its ACK—does the source reclaim retained data.

Network connections, writers, processes, and database transactions can fail independently without elevating optimistic acceptance or stale replies into authoritative evidence. Once capture stops, exact durable draining, stream sealing, and synchronous manifest promotion establish an immutable, digest-verified artifact for review while preserving known gaps and interruptions explicitly. Independent ECG streaming, volatile browser capture, discrete PLX events, and isolated optional preview exercise the surrounding clock, retention, and fault-isolation boundaries end to end.
