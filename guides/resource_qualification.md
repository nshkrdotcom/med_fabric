# Resource and deadline qualification for Fabric 0.5

Current source uses revision-4 capture, indexes and acquisition manifests; SQL,
wire, receipts and source spool remain revision 3. The budgets below are source
contracts, not measured resource ceilings. Historical notes cite `00042` and
`00043` maximum-size runs, but the reports are not distributed in this source
snapshot. Their described slow-reader evidence lacks identified PostgreSQL
backend PIDs. Backend resident-memory evidence remains incomplete. Re-run the
measurements against the exact candidate and collect identified backends.

## Playback and SQL body budget

A request owns one of two root playback slots through synchronous response
construction and `send_resp` handoff. Each slot reserves 536,870,912 accounting
bytes. This is a quota unit, not a bound on BEAM resident or allocated memory.
The root includes playback in capture and verification admission and reserves
one extra verification unit while capturing if no job is already charged.
An overloaded segment request returns HTTP 503 with `Cache-Control: no-store`.
The host tracks immutable readers separately from writable filesystem owners;
read release or DOWN never clears an independent writable registration.

Production callers pass the 134,217,728-byte limit to
`AcquisitionSessions.manifest/6` and `AcquisitionManifest.promoted/6`.
Store enforces it with `octet_length(body::text) <= $4` before returning the
body. PostgreSQL still formats JSONB to evaluate the predicate. The list
refresh has a separate 16 MiB aggregate manifest projection budget. A clinician
can explicitly open one omitted acquisition through the verified reader.

The conservative transfer bound depends on the following properties.

1. A canonical manifest is at most 67,108,864 bytes. The SDK canonical grammar
   admits strings, booleans, null, objects and arrays. Every numeric quantity is
   already a decimal string; JSONB cannot expand exponent-form numeric scalars.
2. Object keys are ASCII identifiers. Strings are valid UTF-8. Under UTF-8
   server/client encodings, PostgreSQL's JSON string escaping must be checked
   against the canonical encoder for quotes, backslashes and every control
   character (PostgreSQL rejects NUL). Unicode and scalar bytes must not expand.
3. Pretty JSONB text adds at most one space after each structural comma or
   colon. Those separators already each occupy a byte in the canonical input.
   Thus, assuming step 2's implementation parity, text length is at most twice
   canonical length. Nesting does not multiply this bound; it only adds more
   individually counted punctuation.
4. JSONB binary transfer has its own version byte and protocol overhead. The
   cap applies to the SQL text representation. The harness records actual
   `jsonb_send` length and a single-column DataRow calculation separately.

This derivation alone is **not PostgreSQL 18 qualification**. Preserve the
reported prior results separately from revised-source evidence. The pinned
PostgreSQL/Postgrex pair must verify the escaping assumptions, high-expansion
and highly compressible cases, and maximum legal current-format evidence. Backend cost and
response retention need actual observations in addition to successful byte and
concurrency checks. Adjust and requalify the accounting reservation if actual
costs require it.

### Available measurement commands

All commands in this section are implemented. They require the selected
Elixir/OTP dependency closure and an owned private PostgreSQL 18 service. From
the repository root, `ops/qc_services.sh run --keep-failure -- COMMAND ...`
provides that service's `DATABASE_URL`. Run the commands below from `apps/exam`
inside that invocation. Do not substitute an existing clinical database.

Create a new case beneath an already owned mode 0700 evidence directory:

```sh
python integration/support/prepare_playback_fixture.py --work /private/a12/high_expansion
```

The helper checks PG18 and UTF-8, records the cluster system identifier and
created database OID, and creates a unique empty database. It writes a complete
private `server.json`, an actual OpenSSL certificate/key, clinician/patient
credentials and an empty `evidence/` directory. The configuration supplies the
exact schema consumed by `ops/run_exam.exs`: a new deployment UUID, database URL,
artifact root, distinct checked loopback HTTP/TLS ports, certificate paths,
cookie secret, no pre-enrolled devices, and the synthetic `encounter`, `patient`
and `clinician` identities. Ports are checked, not held; a later collision must
fail startup. No existing listener or database is displaced.

Generate the real fixture and keep its measurement host running:

```sh
MIX_ENV=test elixir -r ../../config/sources.exs -S mix run --no-start \
  integration/support/max_manifest_fixture.exs -- \
  --config /private/a12/high_expansion/server.json \
  --out /private/a12/high_expansion/evidence \
  --variant high_expansion --serve
```

`max_manifest_fixture.exs` rechecks the empty schema and artifact root before
booting the actual host. It uses native Store/SDK calls, real receipts, journals,
terminal reconciliation and manifest promotion. Both audio and ECG indices
must reach at least 99% of their actual 16 MiB cap and refuse the next legal
gap with `index_limit`. It fills the ordinary Store evidence budget exactly and
requires one additional canonical byte to be refused. Empty, sparse, simulated
or prematurely refused fixtures fail. `high_expansion` uses many empty strings;
`compressible` uses a long repeated string; `escaped` uses the actual canonical
escape width of a legal control character. Repeat each variant with a fresh
case and database. No script changes the production limits or lease policy.

The resulting `maximum.manifest.mej1` and `maximum_fixture.json` contain observed
canonical sizes, real index and manifest digests, receipts, positive limit
checks and the independently verified WAV projection digest. These are native
budget boundary fixtures, not a claim that this family is the mathematically
largest possible revision-4 shape. The separate absolute 64 MiB canonical grammar
superset below bounds that remaining shape question conservatively.

With `--serve`, a second real acquisition is prepared at the same native limits
and left `settlement_pending`. The host also starts actual audio ingress at
20 ms intervals. It suspends only the background coordinator so the driver can
start the actual unmodified `AcquisitionManifest.run/3` deliberately during the
read interval. This measurement graph is reported explicitly; no dummy job,
held playback token, substituted Store query or production test hook is used.
The verification has its original absolute 300-second deadline.

Once `playback_request.json`, `verification_fixture.json` and fresh
`playback_probe.json` exist, run this in a separate process while that host is
still running:

```sh
python integration/support/slow_playback_measurement.py \
  --probe-dir /private/a12/high_expansion/evidence --deadline-seconds 120
```

The host logs in through the real local clinician session. The driver uses
its protected cookie file and issues two real HTTP/1.1 keep-alive
requests. It requires a fresh observed interval with two playback slots, live
capture and the actual root verification job simultaneously present. Accepted
frame and actual durable-receipt sequence counters must advance from the
initial sample; a live capture PID alone is insufficient. Frame-call latency
and durable sample/sequence progression are recorded. It also
requires third-request `503 no-store`, a real urgent stop within two seconds,
two complete matching SDK-verified WAV bodies, successful verification/promotion,
and zero remaining playback/job charges. It keeps an HTTP owner alive and reads
again on the same connection. Missing overlap fails the measurement; it never
manufactures a concurrency result. The 120-second measurement deadline does
not replace the production read or finalizer deadlines.

`slow_playback_measurement.json` contains actual root/BEAM/probe samples, observed
process/Port/FD/mailbox counts, OS RSS/high-water observations, HTTP protocol/body/buffer
values and control/verification outcomes. Pass repeated `--postgres-pid PID`
arguments only for positively identified local backend processes to add their
OS samples; absent or inaccessible samples remain null. Probe snapshots are
private atomic replacements, with bounded retry only for that rename boundary.
All generated configuration, cookies and control files stay private and must
not be included in distributable packages or shared logs.

A stopped reader and a slow drain are not proof of socket backpressure: the
first legal audio segment is about 30 KiB and can fit the transport buffers.
Inspect the actual response retention and account for unreachable keep-alive
request heaps, OTP driver/TLS data and kernel queues from observed evidence.
The locked dependency source review is in
`apps/exam/integration/support/playback_handoff_review.md`; it explains the
synchronous HTTP/1 handoff and HTTP/2 flow-control waits. It is not a runtime
memory measurement. The supplied driver records HTTP/1.1 only; a separately
selected protocol requires its corresponding real protocol run.

Measure the transferred JSONB body independently:

```sh
MIX_ENV=test elixir -r ../../config/sources.exs -S mix run --no-start \
  integration/support/measure_manifest_body.exs -- --stress
MIX_ENV=test elixir -r ../../config/sources.exs -S mix run --no-start \
  integration/support/measure_manifest_body.exs -- \
  --manifest /private/a12/high_expansion/evidence/maximum.manifest.mej1
```

The `--stress` fixture is an exact 64 MiB canonical-grammar superset. It is
explicitly not a clinical evidence fixture. It covers all non-NUL ASCII
controls, quotes, backslashes and valid UTF-8 width boundaries; a separate
actual SQL query requires JSONB's NUL rejection. The second mode accepts the
real verified revision-4 manifest above. The measurement script checks the v4
schema, although its report label still says `supplied_v3_manifest`; interpret
that label as legacy wording, not proof of a v3 reader. Preserve its root, indexes, segments and DB
state and rerun the ordinary installed release reader as well.
The harness creates only a connection-local temporary table, checks server and
client UTF-8 and PG18, measures exact-cap/cap-minus-one transfer, hashes the
canonical input and samples caller/VM process heaps, binaries and local backend
memory. It samples PostgreSQL `/proc` only after matching the process name and
data directory to the queried backend, avoiding another namespace's PID
collision. Its deliberately
long measurement timeout is not the production two-second read budget. A
remote backend's `/proc` samples are unavailable, never zero. Sampling and
backend lifetime high-water marks are reported with their scope.

Stop only the measurement host invocation you started, then clean up its exact
fixture database while the same owned service and original admin `DATABASE_URL`
are still active:

```sh
python integration/support/prepare_playback_fixture.py \
  --cleanup /private/a12/high_expansion
```

Cleanup rechecks cluster identity, database OID and private ownership, and uses
`DROP DATABASE` without `FORCE`. It refuses unknown creation acknowledgements,
changed ownership and active connections. It preserves all fixture/evidence
files. Let the enclosing service wrapper stop its own PostgreSQL instance.
The Python component tests are
`integration/support/slow_playback_measurement_test.py` and
`integration/support/prepare_playback_fixture_test.py`. They test real local HTTP
framing/keep-alive, private input handling, rename races and bootstrap ownership;
PostgreSQL setup calls are mocked in the bootstrap unit suite. Neither suite
qualifies Fabric playback, database behavior or release artifacts.

Run `integration/playback_budget_test.exs` against the shipped Store query
and normal callback, and `integration/manifest_read_fault_test.exs` for file
replacement races. The original 48 MiB fixture hit the SQL deadline before
HTTP measurement; historical notes cite later `00042`/`00043` larger fixtures; those reports are
not included here and cannot qualify this candidate. The revised source still needs fresh evidence
of maximum-fixture promotion, concurrent transfer, capture progress, request
lifetime and resource peaks, including identified PostgreSQL backends, before
closing A12 for this revision.

## Settlement and job deadlines

The finalizer creates one absolute monotonic deadline before spawning a job.
It passes that value through freeze, recovery, successor preparation, writer
admission and Store promotion. Store checks under the settlement lock before
charging a verification attempt and immediately before promotion's first write.
An identical already-sealed proof remains idempotent after the deadline. A
write admitted before expiry may commit afterward; elapsed time is never a
rollback receipt. Cleanup uses its independent bounded retirement wait.

The coordinator retains a job until its locked phase decision is confirmed,
its actual worker is DOWN, and the root proves reservation/gate retirement.
Reconciliation runs once per one-second scan, before computing capacity for
new jobs. One scan timer owns that cadence; committed state is discovered on
the next tick without a separate wake queue or global wake table. Stale
result/DOWN messages cannot release a replacement job. Unknown root/proof or
physical cleanup keeps the job charged.

A playback-only refusal does not spend verification attempts. A committed,
unused settlement row can be reused only after SDK lock-backed absence of its
journal, absence of its entire directory, and root gate/fence quiescence. The
Store rechecks the latest current-generation reserved row before the 33-row
ceiling. Its generation and 2,048-byte evidence charge do not increase on reuse.
An isolated uncertain SQL reservation result starts no filesystem work and is
read back on a later scan. Once physical admission starts, that special case
no longer applies.

The source tests include real SQL barriers and separately identified in-memory
source instrumentation. `ops/test_support/source_barrier.exs` reports the
actual source and instrumented BEAM hashes at execution. These are test builds,
not unchanged installed-artifact evidence. Run the same cases through ordinary
installed consumers and the existing external-fault lanes before release.

## Root, dependency and process changes

The six-package topology and revision-3 SQL schema remain in place. Exam and
Handheld use the shared SDK effective-UID contract while retaining their own
root/guardian policies. Handheld includes an independent lock custodian; process
counts must distinguish actual dynamic owners from module counts.

Store now receives an explicit pair of acquire/release functions for its
control lane. The transaction caller owns the permit, including an uncertain
checkout. Read/effect lanes never acquire one. A managed context must supply a
distinct explicit effect pool; it cannot relabel its control pool as a reader.
The UI, channel, review and proxy membership reads retain their original
clinical access checks and use that read lane.

Conditional readiness changes are not shipped without the required baseline
fault evidence. `integration/background_isolation_test.exs` pauses the actual
application recovery boundary during a `rest_for_one` database restart and
verifies schema/recovery precede Endpoint/background readiness.
`integration/explicit_root_expiry_test.exs` exercises the mandatory explicit-root
cleanup and stale monitor/token fencing.

## Revision-4 focused regression order

Run the fast root policy and reclamation pin tests, Store control-retry tests,
then the two-connection `core/store/integration/effect_lock_order_test.exs` before
any long workload. Run Exam `integration/effect_isolation_test.exs` next: it
pauses the actual chunk fsync and requires heartbeat, audio and independent
control to finish while the barrier remains closed. Its late revoked endpoint
reply is denied although the historical durable receipt is projected.

`integration/chunk_reclamation_test.exs` covers physical quota release for
receiptless abandoned preparations, reachable predecessor survival,
disconnected SQL receipt survival before reconnect, older restored SQL beside
newer files, and actual cleanup-VM death between unlink and directory sync.
The fresh VM must reconcile and finish cleanup while pinned bytes and SQL
receipts remain exact. These source-instrumented tests report their identities
and do not qualify unchanged installed release artifacts.

After focused failures are resolved, run installed cold paired open/restart and
the required external-fault lanes. Observe PostgreSQL locks from a separate
connection: idle control remains responsive while the disk owner holds no SQL
transaction. Record queue and service durations, per-stream ACK distribution,
maxima, timeout cause, retained bytes/inodes and root custody. Collector mode
and source/environment/backend identity must accompany every report; an
attached observer cannot be relabeled a lightweight clean baseline.

Run the SDK-owned reconnect benchmark (`qualification/benchmark_reconnect.exs`
in the MedEx checkout; see the coordinated release manual) against isolated
detached baseline and candidate
checkouts at 1,671 and 7,300 groups. Prepare logical history outside timing.
Warm candidate confirmation with the same unconfirmed tail must show zero
historical segment links, zero historical segment syncs and zero confirmed
payload rereads. Measure cold validation separately, including read/byte counts;
cold verification may scale with history. Zero operation-count evidence is a
required gate, not an inference from elapsed time. Finish native gates and each
1,740-second clean ext4 soak only after the targeted regressions pass.
