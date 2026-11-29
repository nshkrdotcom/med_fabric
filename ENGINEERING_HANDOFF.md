# Revision 4 engineering handoff

**Release date: 2026-11-28. Scope: the sibling `med_ex` and `med_fabric`
repositories. Authority: architectural design revision 4.**

The implementation makes the revision-4 contracts the sole supported contracts.
It prepares source release candidates; it does not establish verified release
readiness. The Elixir/OTP toolchain is unavailable in the implementation
environment. Compilation, actual Mix formatting, ExUnit, Dialyzer, ExDoc,
installed-package execution, Weld and the comprehensive native/service/soak
qualification therefore remain mandatory gates on the qualification host.
No release was published, no source commit was created, and all source changes
remain unstaged. Dependency locks and generated projection outputs were not
invented. The temporary comprehensive runner is intentionally excluded from the
intended source commits.

## 1. Release composition and boundaries

| Public package | Release version | Build | Ecosystem runtime dependencies |
|---|---|---|---|
| `med_ex` | **0.5.0** | Existing Weld projection of MedCore and MedCapture | None |
| `med_ex_opus` | **0.4.0** | Direct Mix | None |
| `med_ex_rtc` | **0.3.0, unchanged** | Existing direct Mix | None |
| `mf_exam` | **0.4.0** | Existing Weld monolith of Domain, Store, Interop and Exam | `med_ex ~> 0.5.0` |
| `mf_handheld` | **0.4.0** | Direct Mix | `med_ex ~> 0.5.0` |
| `mf_preview` | **0.4.0** | Direct Mix | `med_ex ~> 0.5.0`, `med_ex_opus ~> 0.4.0`, `med_ex_rtc ~> 0.3.0` |

The Fabric coordinator remains a coordinator; Domain, Store and Interop remain
private projects. Their version files align with Exam's 0.4.0 source train and
do not introduce public packages. Existing poncho, Blitz and Weld mechanisms
remain the implementation and release boundaries. Public API inventory,
composition inputs, dependency declarations, VERSION files, examples, READMEs,
guides and new release changelog sections were updated. Historical released
changelog entries remain factual history, not supported compatibility contracts.

API revision 3, journal v3, index schema 3, acquisition protocol v3, Fabric
schema/root/manifest v3 and source spool v3 are the current data contracts.
MEX1 and MEJ1 framing retain their byte identities. Weld composition/current
pointer schemas and detached qualification manifest schemas retain their own
existing v2 identities; those tooling formats did not change.

The complete `extensions/med_ex_rtc` subtree was compared byte-for-byte with
its supplied source: 11 original files, no changed or added file. All 13 supplied
Mix lockfiles across both repositories remain byte-identical. These facts do
not imply that the unchanged locks already resolve the new release train.
Actual resolution, review and commits are explicit later steps.

## 2. SDK implementation

### Evidence and effect ownership

`MedEx.Staged` contains volatile admission and pressure information.
`MedEx.Receipt` contains exactly nine durable identity/coordinate fields:
stream, source epoch, descriptor digest, fence, journal identity, generation,
journal digest, durable sequence and durable sample. `MedEx.Closed` contains a
receipt, status and reason. Neither a staged result nor a closed journal is an
independently verified index.

`StreamWriter.push/record_gap` perform no durable effects. Full groups,
configuration boundaries, duplicates, conflicts and capacity refusals do not
implicitly flush. `checkpoint` commits one complete homogeneous group or one
gap as one journal generation. An empty checkpoint is inert. Discard is pure.
Normal finish/interruption requires empty staging and appends, syncs and closes
only. Explicit conflict failure closes from durable truth. A separate terminal
reconciliation verifies physical evidence and installs the immutable index.

Effects carry absolute monotonic `admit_by` and `wait_until` values. Queue and
preflight time consume admission time; a delayed caller cannot renew authority.
An admitted physical operation may settle after admission expires. A timeout
never authorizes client-side kill/replacement or releases a resource early.
Owner-only retirement, trapped owner link exits and actual resource closure
preserve quiescence before reuse. Storage transfer ownership is adopted before
result validation; transferred and untransferred handles have explicit cleanup.

`CheckpointSchedule` is a pure value. The owner supplies one one-shot timer,
checks tokens, preserves the oldest pending deadline and handles pressure/drain
before dequeuing more source data. The standalone example makes this lifecycle
executable without Fabric.

### Bounds, types and physical format

Strong descriptor construction/validation binds the full semantic descriptor.
Typed values require exact fields and canonical byte/semantic round trips.
Sentinels remain distinct from literal strings. Unsigned coordinates accept
canonical decimal u64 values. Canonical JSON validates lexical depth and array
entry bounds before allocating decoded containers. Clock fitting retains exact
rational arithmetic with a 64-probe bound and finite intermediate arithmetic;
there is no lossy float fallback or silent clipping.

Pure preflight checks actual escaped descriptor/identity size, aligned payload
composition, frame/gap credit and closure reserves before durable creation.
Group defaults/maxima are 16/64 operations; pending native bytes are 262,144;
selected maximum payload is at most 65,536 aligned bytes. Aggregate defaults
bound native bytes, frame/span/generation counts, journal/index bytes and
predecessor depth. Fresh source admission reserves at least five remaining
aggregate generations plus a successor link; a terminal-only successor needs
two generations and cannot admit source operations.

The writer caches each frame's payload digest, fingerprint and encoded metadata
accounting. Checkpoint assembles the group once. A frozen predecessor's digest
and length are checked during the same envelope traversal, avoiding another
whole-prefix scan. Logical occurrences remain independently charged even when
immutable native objects share content.

Current files are `stream.mejournal`, content-addressed `.pcm`, `.prefix` and
`.index.mej1` files. Unterminated recovery returns no index. Known-receipt
rollback, missing objects and corruption block; recovery does not guess a
truncation or manufacture interruption evidence. Confirmation verifies and syncs
surviving dependencies in the required order. Generic index/segment reads bind
root incarnation and exact receipt/index identity without requiring a Fabric
manifest.

WAV projection preserves the exact interleaved native bytes, validates integral
rates and whole rows, and accounts for the odd-byte pad in RIFF size while
excluding it from the data chunk size. The final padded u32 boundary is checked.

### Source-reconciliation decision: prepared successors

`Storage.File.prepare_successor/2` is an additive public operation beyond the
design's illustrative method table. Full predecessor verification and immutable
copy must finish outside SQL, while new identity publication requires fresh
protected authorization. The operation reuses `RecoveredPrefix` provenance,
bound to destination, fence, descriptor, predecessor receipt, root incarnation,
directory stamp and planned journal identity. It publishes no identity.
`start_link` checks those bindings and fresh deadlines before publication.

This avoids a new backend, daemon, durable ticket or generic callback framework.
Unpublished prepared files are retained and counted as physical resources;
they are not receipts or evidence. Startup must establish actual quiescence
before classifying such a known attempt as unpublished. Stamps do not protect
against a malicious process running as the trusted service UID; actual final
verification still validates bytes under the design's trusted-root model.

## 3. Fabric host, SQL and finalization

`AcquisitionIngress` is the serial source owner. Ordinary staging stays outside
SQL. The owner runs the pure checkpoint schedule, authorizes one exact pending
group in a protected effect transaction, and retains the gate through actual
writer retirement and recovery. The reference owner deadline is 250 ms; it is
host policy, not an SDK timer. Exam applies explicit profile payload, frame,
native-byte, 64 MiB journal, 16 MiB index and 1,800-second limits.

Control and effect PostgreSQL pools are separate: four and eight connections.
Root-owned try-only control permits precede checkout: one ordinary and one
urgent per exact acquisition, at most two ordinary and three total per root.
Known transaction/connection cleanup permits release; uncertain cleanup does
not. Lock wait is bounded. Urgent revoke may try while ordinary capacity is
occupied, but cannot bypass the acquisition's SQL lock. Admission uses a
pre-query monotonic anchor and the database clock after authorization locks.

The root owns attempt/resource/gate accounting. An independent guardian owns
the OS lock before admission, so killing the root GenServer cannot release the
lock ahead of detached physical workers. Root/lock/marker identity and trusted
ownership are checked, and actual ownership-proof callers are monitored.
Unexpected root or lock-holder loss fails the whole writable VM closed while
the guardian retains exclusion. Graceful release requires actual consumer
quiescence and an acknowledged lock-holder exit; unknown cleanup prevents reuse.
The standalone SDK owner implements the same host-side lifecycle without adding
a service or guardian to the SDK runtime.
Root disk/entry and concurrent writer/verification memory budgets remain finite.
Verification has a configured bounded worker pool and coalesced wakes.

The only schema initializer is `core/store/priv/sql/001_schema_v3.sql`.
It creates or validates a fresh exact current schema; it has no historical
upgrade path. Durable receipts have exact SQL shape/identity constraints and
monotone update rules. The former transport-observation and manifest-staging
tables are removed. Source facts, events and terminal/attempt facts obey bounded
count and canonical-byte accounting, with settlement reserves.

The lifecycle is:

`reserved` → `capturing` → `settlement_pending` → `finalizing` → `sealed`,
with explicit `verification_blocked` and `integrity_blocked` outcomes.

`settlement_pending` closes new evidence admission. It settles actual writers,
final source inventory and terminal-only recovery when necessary. Freeze stores
one canonical immutable bounded input and moves to `finalizing` atomically.
Independent verification/index construction and content-addressed manifest
installation run outside the SQL transaction. One guarded promotion checks the
same frozen identity, root token, expected terminal receipts and exact verified
outputs before sealing. Polls do not create a new job. Bounded transient retry
uses the same snapshot; explicit verification retry requires the frozen digest.
Corruption and resource exhaustion remain distinguishable blocked outcomes.
A known resource refusal consumes the same persisted two-attempt budget as
verification starts, so alternating failure classes cannot create extra retries.
Exhaustion before freeze records `integrity_blocked` with the exact
`settlement_resource_capacity` reason: settlement could not establish closure,
and this does not assert byte corruption. Exhaustion after freeze records
`verification_blocked`. The frozen-input invariant remains intact; operator
retry requires the exact existing digest and never accepts a missing snapshot.
A finalizer watchdog records uncertainty and retains the live worker and root
reservation; it never kills a possibly active filesystem operation and returns
its capacity early. A late result cannot promote an already blocked acquisition.

Clinical review, encounter/actor authorization, exact segment reads, native
observation commit and immutable external-delivery intent remain separate from
acquisition and media. FHIR/outbox idempotency and existing delivery lifecycle
are retained. Media does not create clinical evidence or authorize review.

## 4. Sources, wire and optional media

Fabric now owns directional host/source acquisition codecs, with one normative
inventory and shared vectors in `build_support/acquisition_v3.json` and
`acquisition_vectors_v3.json`. There is no SDK Fabric RPC vocabulary or new
common public runtime package. Durable frame replies, sparse event replies,
terminal close replies and asynchronous finalization phases are distinct.
No accepted receipt, in-band refund or terminal reply index digest remains.

Credit bounds operations and bytes independently. Only exact contiguous durable
coverage releases operations. Gaps stand alone. The initial nonzero receipt
base is established only after authenticated handoff and actual retained local
coverage; comparing unrelated fence generations cannot prove it. Exceptional
fresh refusal with an outstanding suffix closes the binding and replays from
confirmed truth. Last-credit and next-record-does-not-fit paths explicitly drain.

Handheld waveform queues use immutable MBQ1 batch files and independent stream
owners, leaving retained process state as bounded metadata. The local persisted
witness is written before whole-batch reclamation. Startup verifies bytes,
coordinates, hashes, boundaries and retained coverage, including straddling
batches and sample-only gaps. A producer watermark is not durable local/server
truth. Events retain their separate current sparse representation.

Authenticated readmission in settlement, finalization, blocked or sealed phases
does not reopen waveform owners or resume production. It polls finalization
while retaining local evidence and the exact original PLX inventory. Missing or
conflicting sparse inventory fails closed. Production deadlines use an explicit
absent value, because a valid BEAM monotonic timestamp can be negative; numeric
zero is not an expired-deadline sentinel.

Device control is separate from optional monitoring. Its bounded ledger uses
exact command identity/fingerprint/boot/epoch/readback and lookup-only SDK
interlock decisions. A committed source boundary carries reserved control
metadata. A slow optional monitor may drop view intervals without delaying the
raw source or control ledger. Qualification verifies every retained monitor
interval and the actual applied boundary; it separately verifies complete raw
source coverage.

Browser capture composes a 28-operation window with 30 buffers, negotiates byte
budget, uses a bounded independent drain envelope and handles unsolicited
committed duplicates and terminal identity. Reload/exhaustion produces an
explicit known gap or unknown tail; a transient staged result never becomes a
durable receipt. The 115-test JavaScript suite exercises the current shared wire
and receipt corpus, replay, pressure and finalization behavior.

Preview retains fixed source slots, bounded fanout and coalesced wake delivery.
Exam's optional HTTP path has explicit named feed/signaling Finch pools,
connection/worker limits, no queued requests and absolute lifecycle deadlines.
It uses try-only effect-pool authorization, never recording control capacity.
Uncertain request/peer cleanup quarantines the capacity instead of replacing a
possibly live resource. Optional subtree restart closes its actual owners and
connections before reuse. Disabled/unwatched/expired/stale media cannot create
new authorized evidence work.

Opus uses one positive consecutive u64 operation counter. Busy or refused
operations do not consume an ID. The unbounded accepted-ID set, 100,000-operation lifetime
cutoff and production executable override are deleted. Tests cover more than
100,000 operations and the pure u64 exhaustion boundary. RTC itself is unchanged
and remains in the complete regression matrix, including real TURN coverage.

## 5. Deletion and contract reconciliation

The implementation removes displaced mechanisms rather than retaining alternate
paths. Important removals are:

- SDK `Wire.Control` and its obsolete tests; the host protocol is Fabric-owned.
- Accepted receipt fields and hybrid staged/durable parsing, old receipt corpus,
  old frozen-format fixtures and former journal/index readers.
- Writer-owned timers, implicit flush-on-stage/boundary/conflict behavior,
  terminal full verification/index installation and timeout-driven replacement.
- Fabric v2 SQL/root/manifest acceptance paths, transport-observation writes,
  manifest-staging state and the unused acquisition wrapper.
- Production `Barrier` module, its environment selectors and fixture-dependent
  production branches. Precise fault instrumentation exists only in ops tooling.
- Per-waveform-record local queue writes and shared source/monitor ownership.
- Opus accepted-ID history and executable override; stale tests/dependencies tied
  only to the removed mechanisms.
- Qualification tooling's automatic source commits and host-specific TURN path.
- The redundant Exam network wrapper that reran the canonical native suite,
  and a duplicated six-file integration invocation. The actual native runner,
  complete report verification and all unique integration tests remain.

A wrong-schema malformed-input rejection test is not a legacy decoder. Current
successor recovery, restored current-catalog reconciliation and sparse event
records are required current behavior and are retained. Searches covered code,
fixtures, public inventory, SQL, docs and package composition, not only runtime
call sites. Public type fields, struct patterns, effect argument shapes, SDK/host
read expectations, supervisor ownership, SQL state transitions and source/host
wire fields were cross-reviewed.

### Normative acceptance map

The following map identifies implementation and executable evidence. **Added or
updated Elixir test source is not reported as an executed passing test.**
The cited files are repository-relative, prefixed by repository when needed.

| Criterion | Implemented boundary and evidence | Qualification status |
|---|---|---|
| S1: exact typed/canonical contracts, descriptor binding, sentinel/u64/rational limits, padded WAV | SDK `revision3_contract_test`, `current_format_golden_test`, `contracts_test`, `clock_align_test`, `semantic_vectors_test`, `wav_test`; published `guides/current_format.md`; independent Python and Node corpus | Independent Python/Node passed; Elixir parity pending |
| S2: pure stage/refusal/conflict/discard, no SQL, one-group schedule, pressure and timeout retirement | `stream_writer_test`, `staging_headroom_test`, `host_integration_test`; standalone `owner_test`; Exam `ingress_bounds_test` | Static review complete; runtime pending |
| S3: physical barrier failures, known receipt/rollback, ownership/quiescence, bounded imports and closure reserves, unindexed terminal recovery | `storage_conformance_test`, `storage_contract_test`, `storage_enospc_test`, `staging_headroom_test`; Exam recovery/root tests; independent artifact mutations | Independent verifier passed; real SDK/filesystem faults pending |
| S4: cutoff vs wait, DB/backend loss, one historical group, gate and permit lifetimes, pool isolation | Exam ingress/root/integration tests; Store `device_admission_test`; ops backend/process fault scenarios; bounded ordering/permit model | Bounded model exhausted successfully; runtime service tests pending |
| S5: exact operation/byte credit, explicit drain, gap/terminal/handoff, no refund, bounded browser buffers | SDK `credit_test`/receipt corpus; directional codec tests; both browser test files; native source assertions | Browser 115 passed; Elixir/native sources pending |
| S6: independent local queues, verified MBQ1 batches, P/L/D, whole-batch reclaim, actual quota and control outcomes | Handheld spool/monitor/session/wire tests; ops independent queue/monitor oracle and paired fault/capacity scenarios | Source complete; Elixir/native execution pending |
| S7: settle/freeze/mutation matrix, async same-snapshot verification, promotion/restart, clinical idempotency | Store schema constraints/phase guards; Exam recording/schema/outbox/review tests; manifest/DB fault cases; independent core host and HAPI | Static review complete; service/runtime qualification pending |
| S8: optional media isolation, bounded slots/pools/fanout, actual cleanup, u64 Opus lifetime | Preview feed/peer/capability tests; Exam preview isolation; Opus lifecycle/native protocol tests; off/on clean soaks | C build/I/O checks passed; actual codec, media runtime and soaks pending |
| S9: installed public closure, external standalone owner, recorded multichannel/event-only source, independent artifacts, current vectors, asset/TLS/privacy | SDK `qualification/check_installed.sh` and `verify_outputs.py`; existing consumer/source/detached matrices; asset checker; proxy/privacy tests | Golden/asset checks passed; actual Weld/installed outputs and service identity gates pending |

The acceptance map covers the design's normative families; the comprehensive
runner also preserves the pre-existing clinical, detached, network, privacy,
source-closure and package-tooling qualification. No architecture obligation is
left as a TODO or proposed follow-on implementation. Runtime findings may still
require corrections before release, as with any uncompiled source candidate.

## 6. Independent conformance and S9 consumer

`med_ex/qualification/verify_artifact.py` is a read-only standard-library Python
implementation of the published current format. It independently checks exact
canonical/typed values, MEX1 fields, MEJ1 framing/chain, imported prefixes, native
objects, frame fingerprints, coverage, terminal/index identity and known-receipt
rollback. It also checks PCM WAV size/padding. It does not call Elixir, consume
Elixir-decoded maps, repair artifacts or authenticate a source merely from hashes.

`qualification/test_verify_artifact.py` includes deliberately mutated,
truncated, corrupt, missing and rollback cases. The shared golden corpus has
11 physical files and canonical manifest SHA-256:

`60fa4656a9cbaadc8c902b5e2a4a424665ddefc63ade97f6ad8f09fcb4e1382c`

The 51-case current receipt corpus SHA-256 is:

`36abb605ece072b8ad59e47c119975abb0c8bd17921605e707aac74e7d1adae7`

The shared host/source acquisition vector SHA-256 is:

`261cd30d8746a949f12dd858495bc728ff8156ee216704e8e94d384613513bae`

The sole public dependency of `examples/standalone_owner` is `med_ex ~> 0.5.0`.
It has its own Mix project, root owner, source owner, tests and capture entry
point. The default fixture is a recorded software-generated two-channel trace,
64 rows/256 bytes, with process and hash provenance. It is distinct from the
Fabric reference source and makes no physical-device or OEM claim. Fixture
SHA-256 is:

`40bdf3b81fac45a0c0146a2fc7c4a7aa59e89d80332b90270e27370a5611f265`

The authoritative exact fixture hash is also recorded in the example's
`fixtures/SHA256SUMS`; qualification checks it before use.

The example is included in the SDK composition assets. The S9 runner copies it
to a new directory outside both repositories, verifies the installed archive's
files/modes/closure and compiled source locations, runs its tests and capture,
and independently compares the resulting native bytes and per-segment WAVs
against the source. Event-only values, known/unknown results, owner scheduling,
discard, confirmation and successor replay are included. No lockfile was
fabricated for this new external project.

Example after genuine package installation:

```sh
cd /private/external-owner
mix deps.get
mix test
mix run capture.exs -- /private/new-owner-output
python3 /absolute/med_ex/qualification/verify_outputs.py /private/new-owner-output
```

These commands have not been executed with Elixir in this environment. Passing
the Python/Node golden tests does not establish that actual Elixir output agrees;
the installed capture comparison is the mandatory cross-runtime proof.

## 7. Checks actually executed

| Check | Observed result |
|---|---|
| SDK short existing dispatcher, `build_support/qualify_projects.sh sdk --checks-only` | PASS: 49 tests across qualification command, fixture, project dispatcher, candidate builder, native build boundary and native I/O suites |
| Fabric short dispatcher, `../med_ex/build_support/qualify_projects.sh fabric --checks-only` | PASS: 115 JavaScript tests, 13 native-runner contract tests and 6 soak-report verifier tests |
| Independent current-format Python tests | PASS: 16 tests |
| Independent Node current golden-byte tests | PASS: 5 tests |
| Bounded ordering/permit model with 500,000-state cap | PASS: stream 405,723 states/1,310,735 transitions; permit 361 states/1,776 transitions; both completely exhausted |
| Separate pressure/credit/pipelined-suffix model | PASS: 14,748 states/39,506 transitions, 19 reached actions; all five profiles exhausted under 100,000 states |
| Native C build boundary | PASS: 18 cases in the SDK dispatcher |
| Native C I/O/protocol boundary fixtures | PASS: 13 cases in the SDK dispatcher; these do not substitute for the actual pinned Opus codec |
| Exam final browser asset revision/hash verification | PASS: revision 0.4.0 and all three physical files |
| Temporary runner shell parsing and fail-closed entry checks | PASS: syntax and expected nonzero/logged incomplete results; no full qualification performed |
| Standalone root-lock helper | PASS: OS exclusion while held, explicit release with exit zero, and successful subsequent acquisition; child-BEAM fault tests remain unrun |
| Original RTC subtree and supplied Mix locks | PASS: RTC unchanged; all 13 locks unchanged |
| Final host lifecycle lexical scan | PASS: 76 changed Elixir files, zero lexical delimiter/block/whitespace findings; this is not parsing, compilation or ExUnit |
| Whitespace/deletion/source inspection | Completed; final repository diff checks are part of the delivery verification |

The first candidate-builder regression run failed because the test counted a
`build.log` symlink as a build-attempt directory. The builder was correct. The
test now counts real directories and verifies the symlink's target; the complete
49-test dispatcher was rerun successfully. The initial 100,000-state model run
correctly failed as incomplete; the finite model then exhausted under the larger
cap, without dropping transitions or weakening invariants. The subsequent
pressure/credit model was run separately: nondividing 60,000-byte frames,
variable legal frame sizes, operation/byte windows, one-slot sample-only gap,
last-credit drain without another buffer, and refusal with a pipelined suffix.
It requires closure without refund and replay only from confirmed D, with one
reconnect. Its diagnostic command does not claim a complete combined model run.
The default qualification command now requires all three explorations.

The actual pinned libopus build was attempted. Both available download locations
returned HTTP 403 and no pinned archive was locally available. Therefore actual
codec compilation/protocol execution is **NOT RUN**, despite the passing native
C boundary fixtures. Supply the exact tarball on the qualification host.

Also **NOT RUN**: Mix dependency resolution; formatter; warnings-as-errors
compilation; BEAM export/type checks; ExUnit; Credo; Dialyzer; ExDoc; actual Weld;
external installed owner; installed artifact comparison; PostgreSQL/HAPI/native
service suites; Chromium microphone/media integration; real TURN; physical
ENOSPC; full fault suite; and both long soaks. They are required stages, not
waived requirements. No output from these tools was hand-created.

## 8. Exam asset identity

`apps/exam/lib/mf_exam/exam_application.ex` pins revision **0.4.0** and:

| Asset | SHA-256 |
|---|---|
| `exam.js` | `e66a8f21dba4e6847c373c814e2a5dddf79509c440dc1245e8c6a4d9baf8aacf` |
| `acquisition.js` | `a3e7947d096f465d6c006f8059101b691c7f5cd62851f2a9e077037c9ac9229e` |
| `acquisition_worklet.js` | `60490d56a062445d66606f9f6a4839c4b853833ed021e62d482bf86378c46f4b` |

Run `python3 ops/verify_asset_hashes.py` after any browser edit. The final package
resource tests and detached verifier also check installed bytes. A source-side
hash pass alone is not proof that the future Weld artifact contains those bytes.

## 9. Comprehensive qualification and debugging

The one temporary driver is `med_fabric/ops/qualify_v4_release.sh`. It reuses the
actual repository project, consumer, candidate, service, native and soak tooling.
It runs sequential major stages and does not duplicate full custom versions of
those systems. It is intentionally untracked and must not enter either intended
source commit. It has not been used to run the full lengthy qualification here.

### Host prerequisites

Use the exact `.tool-versions`: OTP 29.1.2, Elixir 1.20.5-otp-29 and Node 24.19.0.
Provide Python, compiler/build tools, Git, OpenSSL, jq, curl, flock, timeout,
PostgreSQL 18 server tools, the system libopus shared decoder used by the
independent protocol oracle, Docker, coturn and locked Playwright/Chromium.
Provision the existing digest-pinned HAPI image and libopus 1.5.2 archive:

`65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`

Set `MED_EX_OPUS_TARBALL` to its absolute path. Soaks require an owned ext4
directory. ENOSPC requires a separate empty owned ext4 loop mount with the
existing `.med-ex-enospc-fixture.json` marker: exact schema
`medex.enospc_fixture.v2`, absolute mount, actual `/dev/loopN` source and a
`max_fill_bytes` value between 1 MiB and 1 GiB. Do not point this at existing data.
The runner never provisions loop devices or clears an arbitrary directory.

The runner refuses inherited database/service targets, production Exam config,
source selectors and Mix path overrides. The existing service runner creates
fresh private PostgreSQL clusters; the core-host callback verifies the actual
`SHOW data_directory` and creates two new random databases inside that cluster.
It never drops an existing database. Fresh evidence and candidates remain
outside both checkouts and outside ENOSPC storage.

### Preparation, commits and first full run

1. Review both repository diffs and the supplied commit-message texts. Use the
   diagnostic dependency/formatter invocation below to execute real `mix setup`
   with the SDK selected from its sibling source for ordinary Fabric checks.
   Review generated locks and formatting. Candidate registry lock resolution
   remains a separate later step; unpublished releases cannot be resolved from
   the official registry by guessing checksums.
2. Commit the reviewed implementation and genuine locks yourself. Leave
   `ops/qualify_v4_release.sh` untracked. Do not use a blanket staging command
   that includes it. Check `git diff --cached --name-only` before committing.
3. Run the default complete command from the Fabric root, choosing new private
   paths. Its first line is the exact `tail -F` command for the consolidated log.
   Run that command in another terminal.

For the initial dependency and formatter diagnostic, after provisioning the
listed prerequisites, use new paths and the same safe storage fixtures:

```sh
cd /absolute/med_fabric
export MED_EX_OPUS_TARBALL=/absolute/inputs/opus-1.5.2.tar.gz
bash ops/qualify_v4_release.sh --from dependencies --fix-format \
  --evidence /private/bootstrap-diagnostic-01 \
  --candidates /private/bootstrap-candidates-01 \
  --volume /mnt/qualification-ext4 \
  --enospc-root /mnt/qualification-enospc
```

This is diagnostic only. It stops at the first real failure or at the candidate
clean-tree gate while implementation changes remain uncommitted. Inspect the
logged stage/command, correct failures and review its generated changes. Do not
treat that expected clean-tree stop as permission to disable the gate.

After review, the explicit staging/commit commands are below. The message paths
must refer to the supplied text files outside the checkouts. Stop if the Fabric
staged inventory includes the temporary script.

```sh
cd /absolute/med_ex
git add -A -- .
git diff --cached --check
git diff --cached --name-only
git commit -F /private/med_ex_commit_message.txt

cd /absolute/med_fabric
git add -A -- . ':!ops/qualify_v4_release.sh'
git diff --cached --check
git diff --cached --name-only
git commit -F /private/med_fabric_commit_message.txt
```

Then start the complete run from the Fabric root:

```sh
export MED_EX_OPUS_TARBALL=/absolute/inputs/opus-1.5.2.tar.gz
bash ops/qualify_v4_release.sh \
  --evidence /private/qualification-01 \
  --candidates /private/candidates-01 \
  --volume /mnt/qualification-ext4 \
  --enospc-root /mnt/qualification-enospc
```

| Stage | Required work, in order |
|---|---|
| `prerequisites` | Exact tool/native-input and safe filesystem checks; shell/Python/Node/C tests; vectors; asset hashes; actual pinned Opus build/protocol |
| `dependencies` | Real dependency resolution; warnings-as-errors compilation in dev/test/prod, private component boundaries and maintainers |
| `static` | Formatter check, strict complete Credo, nonempty Dialyzer coverage, ExDoc with warnings as errors, compiled API/architecture checks |
| `fast` | Ordinary unit/contract tests, tooling tests and isolated fast PostgreSQL integration; explicitly excluded slow suites appear later |
| `candidates` | Actual MedEx candidate Weld first; exact upstream registry; genuine downstream locks; provisional six archives; installed S9 capture and independent artifact/WAV verification |
| `slow` | Optimized full SDK consumer and Fabric source lanes, remaining startup deadlines, bounded model, ENOSPC, unchanged RTC TURN, independent core host, all native/fault/browser/HAPI/detached gates; then both 1,740-second soaks, off and isolated, sequentially |

A cold complete run can take hours. The two clean captures alone take 58 minutes.
Commands have finite deadlines, logs preserve actual exit codes, and timeouts,
missing tools, omitted mandatory report fields or incomplete stages fail closed.
Stage output remains concise; nested wrappers write underlying command output
to the same real-time log. Evidence also retains the exact driver, its SHA-256,
escaped invocation and source HEADs so removing the temporary file later does
not remove the qualification command record. Python bytecode generation is
disabled so checks do not contaminate clean source. Temporary source selectors
are removed only if
their bytes still match the exact selector the runner created.

### Failures and resumed diagnostics

Return the failing stage, command, actual exit status and relevant log excerpt.
Use a fresh evidence directory for each diagnostic run:

```sh
bash ops/qualify_v4_release.sh --from static --fix-format \
  --evidence /private/format-diagnostic-01 \
  --candidates /private/candidates-01 \
  --volume /mnt/qualification-ext4 \
  --enospc-root /mnt/qualification-enospc
```

`--from` accepts the six stage names above. Every resumed run, even
`--from prerequisites`, and every `--fix-format` run is diagnostic only. It never
writes a complete-qualification outcome. Review formatter changes, fix the
actual failure, execute the smallest relevant checks and commit the correction.
Then restart the default complete command against final committed identities.
The runner validates safety boundaries even on resumed diagnostics.

If candidate synchronization generates changed Fabric locks, the default run
stops for human review. Commit those genuine lock changes, retain the candidate
directory and start a new default run with a new evidence directory and the same
`--candidates` path. Its upstream lock/source identities must still match. A
MedEx source change requires new upstream candidates. No script automatically
commits, resets source, invents lock entries or declares a partial run complete.

The deterministic fault cases deliberately load
`ops/handheld/fault_build.exs` before application startup. It recompiles only
named installed modules in memory, requires exact seam counts and records base
source and instrumented source/BEAM hashes. Those cases are labelled
`instrumented-test-build`. Separate installed-candidate scenarios and clean
soaks use unmodified installed bytes. Production packages contain no selector,
ExUnit detection or process-dictionary switch. Do not equate the two classes of
evidence.

## 10. Final Weld and release-train sequence

The existing candidate construction entry points, when used manually, are:

```sh
cd /absolute/med_ex
build_support/prepare_candidates.sh sync /private/new-candidates
# Review and commit the actual downstream lock changes, if any.
build_support/prepare_candidates.sh build /private/new-candidates
```

The comprehensive driver uses these same implementations after earlier source
gates, avoiding a repeated full source qualification during synchronization.
MedEx candidate Weld must precede all downstream installed-artifact proof.
A provisional Fabric Weld is required to obtain the actual `mf_exam` archive
being tested; it does not complete the final release train.

After a default complete run passes all mandatory stages, resolve every defect,
retain the exact source/archive/evidence identities, and remove only the
temporary driver. It was excluded from the intended commits; its removal must
not change any qualified package source.

```sh
cd /absolute/med_fabric
git status --short
rm -- ops/qualify_v4_release.sh
git status --short
# Both source checkouts must now be clean.
cd /absolute/med_ex
build_support/check_consumers.sh --registry \
  --registry-manifest /private/candidates-01/candidate-inputs.json \
  --evidence /private/final-fabric-registry -- \
  /absolute/med_fabric/build_support/prepare_qualification.sh \
  /absolute/med_ex /private/final-fabric-weld
```

This command serves the exact retained six candidate archives through the
existing registry helper and invokes the real installed Weld in
`med_ex/tools/maintainer` against Fabric's actual manifest. A new registry
invocation has a fresh private URL/key, so retain its new evidence and recheck
the actual resolution; it must preserve qualified package bytes. Inspect actual
Weld help/status/verification output and the returned bundle path. Compare
source, bundle and archive identities with the qualified candidate; any changed
input or output requires requalification before release completion.

After those comparisons and the installed tool's verification prerequisites
pass, use its existing track command and the actual returned identity:

```sh
cd /absolute/med_ex/tools/maintainer
mix weld help verify
mix weld help status
mix weld help track
bundle=$(cat /private/final-fabric-weld/bundle-path)
bundle_id=${bundle##*/}
test "${#bundle_id}" -eq 64
mix weld track \
  --manifest /absolute/med_fabric/build_support/weld.exs \
  --artifact mf_exam --identity "$bundle_id" \
  --branch projection/v2/mf_exam
```

`track` is the later human-run projection-branch action. It is not an instruction
to invent a source commit or bypass installed Weld verification. Never
hand-create a projection, current pointer, bundle ID, release record or tracking
commit. Neither preparation nor tracking publishes a package.

Finish release tags and publication only under separate explicit owner action,
after checking the chosen registry versions are unused. There are five new
releases; do not republish RTC 0.3.0. Publish upstream SDK/Opus before resolving
and releasing dependent Fabric packages. Every official dependency/registry
change must be resolved with real Mix and checked against actual downloaded
artifacts before downstream release. Run official installed/detached checks;
refresh `examples/hex_smoke/mix.lock` only when the real official packages exist,
and commit that real result. Remote equality/publication gates require real
remote refs; no local evidence can substitute for them.

## 11. Qualification that software cannot establish here

The bounded model is qualification tooling, not production architecture. Its
reported finite exploration proves only invariants of its stated abstraction.
A stronger formal assurance claim requires an explicitly reviewed model scope,
assumptions/refinement and independent review, rather than treating its state
count as proof of the BEAM implementation or filesystem.

Physical power-loss qualification requires named storage media, controller,
filesystem/mount/cache settings and actual power interruptions at the relevant
barriers, checked against prior source witnesses. Process kills and ENOSPC do
not establish power-failure durability. Hardware qualification requires actual
device/firmware, clocks, calibration, transports and sustained power/thermal/
storage conditions. Deployment qualification requires approved security,
privacy/retention, credential rotation, backup/restore, availability and incident
ownership. Clinical readiness requires a named intended use and approved
modality-specific timing, loss, alignment and interpretation criteria.

The implementation supplies the mechanisms and qualification gates. Source
completeness, verified software release readiness, hardware durability and
clinical readiness remain distinct claims.
