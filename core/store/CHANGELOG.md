# Store changelog

## [0.6.1] - 2026-12-06

- Preserve successor tokens during retired-run reconciliation; authorize rearm
  in the mutation transaction and preserve the durable inhibit cut point.
- Check sealed candidate identity and exact run-arm/promotion readback.
- Guard parked rearm and retired settlement updates against stale run tokens.
- Exercise real PostgreSQL rollback and dropped COMMIT replies for arm,
  finish and deployment inhibit.
- Add wire-fault controls for discarded arm/inhibit COMMIT and unavailable
  finish readback across reconnect.
- Full source and installed qualification remain pending.

## [0.6.0] - 2026-12-05

- Align private source component with `mf_exam` 0.6.0 and `med_ex ~> 0.7.0`.
- Enforce PostgreSQL durability policy on every physical connection via
  `after_connect`, typed `ordinary`/`urgent`/`effects`/`offline` lanes, and
  typed `Postgres.write/3` rollback/unknown taxonomy (verified with live TCP
  commit-reply drop and DML/FK overlap tests).
- Add stored `artifact_key`, SQL-only atomic settlement expiry, durable
  finalizer run arming/backoff, `DeviceCommands.request/6` idempotency with
  persisted `readback_exhausted` result, and Ed25519 `Deliveries.settle_attempt/5`.
- Add streaming 20-table `MFRI4` recovery inventory, `Recovery.block_integrity/1`,
  and native cluster/timeline/LSN backup-cut `Recovery.reconcile_offline/3`;
  remove legacy in-memory `Recovery.inventory/1` and `verify_aggregate/4`.

## 0.5.0 - 2026-12-03

- Replace physical capture with revision-4 inline chunks, exact predecessor
  references and authenticated range playback; keep SQL, wire, receipt and spool
  revision 3 and package versions unchanged.
- Separate short authorization/projection transactions from every storage
  barrier; enforce canonical acquisition/session/attempt lock order and an
  explicit heartbeat NO KEY UPDATE mode. Retry completed 55P03 only once in the
  failed phase's original budget.
- Serialize open takeover and single-use effect authorization under the root
  gate, preserve local deadlines through owner DOWN, and suppress late replies.
- Extract pure root gate/ledger/control policies and cohesive Store authority,
  effects, attempts and settlement helpers. Add reconciled automatic maintenance
  with explicit durable receipt/predecessor/reader/frozen/unknown evidence pins.
- Add actual chunk-fsync endpoint isolation, two-connection SQL ordering,
  reclamation/restored-snapshot/cleanup-VM-crash regressions and production
  per-operation timings. Runtime and installed qualification remain separate.


- Align this private source component with Exam 0.5.0; it remains unpublished.
- Preserve clinical and revision-3 SQL/FHIR semantics. Store admission and
  deadline changes are qualified through the actual Exam and private-core paths.
- Key the existing bootstrap advisory lock by schema OID, preserving same-schema
  exclusion while allowing independent schemas to migrate concurrently.

## 0.4.0 - 2026-11-30

- Require the revision-3 SQL baseline; preserve earlier evidence outside the new
  namespace. Remove transport observations and persistent manifest staging.
- Add protected group effects, root-owned permit accounting and exact mutation,
  metadata and closure budgets.
- Freeze one immutable acquisition input and promote one independently verified
  manifest. Preserve atomic native review and outbox transactions.

This is a private component version, not a separately published package.

## 0.2.0 - 2026-11-26

Replace the former schema with the fresh revision-2 relational contract.
Add explicit database/transaction acquisition operations, actor/request replay,
immutable native evidence/decisions/observations, atomic export intents, pinned
delivery mapping and outcomes, schema/deployment identity and coordinated restore
checks. Remove global database defaults and legacy recording relations.

This component remains private; it is included only in the `mf_exam` 0.3.0
monolith and is not a separately published package. Native qualification pending.

# Clinical persistence and audit changelog

## 0.1.0

- Implemented `MedFabric.Store.Postgres` and `MedFabric.Store.Records` backed by
  `priv/sql/002_evidence.sql` with SQL-enforced audio/vital evidence variants,
  atomic acceptance + FHIR outbox commits, and advisory-locked schema setup.
