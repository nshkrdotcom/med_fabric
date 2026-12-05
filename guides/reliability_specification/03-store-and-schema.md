# 03 — Store, SQL authority and direct schema

Implements R01–R03, R09–R12, R17–R18 and the SQL portions of R21–R22. Source anchors: `med_fabric/core/store/lib/mf_store/postgres.ex`, `acquisition_sessions.ex`, `acquisition_sessions/{authority,attempts,effects,policy,settlement}.ex`, `encounters.ex`, `device_sessions.ex`, `records.ex`, `deliveries.ex`, `device_commands.ex`, `recovery.ex`, `control_retry.ex`; `priv/sql/001_schema_v3.sql`; Exam `exam_application.ex`, `context.ex`, `device_root_lock/control.ex`. Review the entire lock graph before deleting the existing permits: the replacement is PostgreSQL serialization, not unbounded concurrency.

## 3.1 One SQL authority, three explicit lanes

Existing four control and eight effect connections become two ordinary, two urgent and eight effect connections. This is an initial capacity-preserving choice, not a throughput assertion. `Context.db` becomes typed ordinary handle, `Context.urgent_db` becomes typed urgent handle, `Context.effects` remains typed effect handle. Rename `db` to `ordinary` everywhere if preferred; use one spelling in the implementation. Store API selects an explicitly passed handle, not a named global or automatic fallback. Runtime structs contain `pool`, `lane`, `durability_policy` only; bootstrap/test handles explicitly marked, never a bare atom fallback. `Postgres.pool/1` unwraps only known typed contexts. Raw query helpers accept transaction handles only unless a named read API uses bounded pool checkout. Delete `admission` field, permit/release calls, root Control module/state/messages, `acquisition_ids` and `control_class` options, `control_ids/2` historical list and associated set equality assertion. Do not delete root effect authorization, single-use token, gates or reservation ledger.

| Lane | Allowed work | Not allowed |
|---|---|---|
| Ordinary (2) | authenticated query/creation/review/manual, command request/status, delivery claims/projections, ordinary state transition | file/device/network I/O in transaction, urgent fallback |
| Urgent (2) | revoke/stop/expiry/expire_unadmitted, bounded close authority transition, critical deadline checks | large history enumeration, preview, arbitrary caller-chosen urgency |
| Effect (8) | short authorize/project-effect and existing bounded evidence operations, exact proof fetches under root capability | holding connection during file work, HTTP, preview flood |
| Offline recovery (explicit non-listening mode; reuse pools) | catalog page, exact inventory, schema check, block/reconcile | serving traffic concurrently, unbounded body lists |

Maintain queue:false for normal operation and explicit timeouts; ordinary checkout refusal returns retryable before application mutation. Use bounded, separately specified read budgets; no 2s hard global cap on large offline work. Urgent workers use bounded candidate pages and short per-row transactions; connection isolation guarantees checkout opportunity, not absence of SQL row contention. Reserve no additional arbitrary per-encounter cap. Existing `ControlRetry` retry deadline remains monotonic; retries only known safe rollback/contention or no submission, never generic ambiguous outcome.

### Lock graph and direct transition rules

Before patching, enumerate all DML in Store and Exam. Generate table/function → rows/lock mode/order matrix from source and SQL statement tests. Use the existing encounter-first two-family lock graph rather than impose an incorrect universal grant-before-acquisition order. Deployment identity only for bootstrap/offline global transition; first lock encounter for any new admission, authority mutation or binding-authorized operation. Under encounter UPDATE (admit, create, close, grant change), existing code can take authority rows then acquisition/session; encounter exclusivity excludes concurrent same-encounter shared binding transactions. Under encounter SHARE (`Authority.snapshot!(:update/:heartbeat/:share)`), take acquisition then session then authority SHARE (the actual current order); finish with attempt/fact/command/outbox rows as required, never upgrade encounter SHARE to UPDATE mid-transaction. Settlement suffix transactions may take acquisition/session without encounter lock only if they never then acquire an encounter or authority lock; convert expiry to encounter-first `:update` because it rechecks authority. Cross-encounter shared credential rows need their own review: runtime credential enrollment should not take encounter locks after credential mutation; any future global credential revoke should update credential authority atomically and leave per-encounter expiration to urgent scanning. No transaction may acquire an earlier lock after a later one without proving exclusion. Multiple IDs sorted by canonical primary key; stable order in SQL `ORDER BY ... FOR UPDATE` where applicable. Be careful with `authority.ex` existing modes: `:update` encounter SHARE then acquisition/session UPDATE; `:settlement` avoids encounter lock, acq UPDATE/session SHARE; `:heartbeat` narrower modes. Preserve intentional suffix locking and verify no cycle; do not simply lock all rows everywhere. PostgreSQL FK checks take implicit row locks too.

`encounter_scope`: take encounter lock before deciding current eligibility, and evaluate live child rows within same tx (not pre-read all historical IDs). Create/admit operations must acquire the corresponding encounter lock and recheck encounter open, browser/device grant current, generation and session. Close/revoke must make authority invalid atomically with bounded affected live rows; the existing `DeviceSessions.revoke` and `Encounters.close` take encounter UPDATE then update grant/encounter and authorized sessions. Keep that serialization and scope session updates to actual live phases where needed; do not resurrect historical frozen generations on re-grant. The current one_active_profile partial index bounds active acquisitions per encounter/profile, not historical IDs; no scan of immutable historical acquisitions, no interleaving that lets a new admit pass a closed encounter. Audit `Encounters.close`, `DeviceSessions.authorize/revoke`, `Records`, `Deliveries`, browser creation/admission, command request and `Effects`. Where revoke touches credential/grant, use row locks in same documented order; prefer authority-state predicate checked on every new admission rather than rewriting all historical acquisitions. Existing prior-authorized physical effect may still project exact receipt after revoke; that is not new admission. Test close/admit and revoke/heartbeat at every lock edge. Do not serialize all encounters globally. Remove exact set-comparison only after these tests prove no lost authority exclusion.

A transaction that closes a heavily populated encounter must not hold locks while waiting for quiescence. It sets durable authority invalidation and returns; expiry/finalizer discovers affected current sessions by indexed predicate. A batch of 64 is scheduling, not an eligibility limit. All per-ID APIs recheck the selected row independently of scan results.

## 3.2 Durable PostgreSQL admission

Select `policy = %{commit: :local_durable, ...}` for this baseline from explicit deployment config. Baseline local durable accepts PostgreSQL modes local, remote_write, on, remote_apply (all flush local WAL; remote_write does not promise remote flush); independent remote durability policy is not in this baseline. Never infer independent replica guarantee from mode alone. If explicit mode is required, startup options set exactly that mode; otherwise preserve and validate operator session setting. Reject off, unsafe server fsync/full_page_writes, recovery/read-only for write lane; validate effective database/session, deployment identity and search_path. Role has no privilege to change server settings/schema in runtime; bootstrap/recovery admin controlled separately. `after_connect` executes on each real connection/reconnect, with startup failure reported; do not let a pool appear ready merely because SELECT 1 on one connection works. For pool readiness, establish that configured number of connections can be used or explicit readiness criteria verified in pinned DBConnection, with a bounded deadline; each checkout is safe independently by callback. No endless connection retry presented as ready.

Require all 20 authority relations to be ordinary permanent tables (`relkind` and `relpersistence='p'`). Add ordered relation name/type/persistence to the existing `Postgres.schema_fingerprint/1` contract and verify the exact expected values in `migrate/2`, after bootstrap and on each structural runtime recovery. This eliminates per-connection catalog branching, including the empty-schema bootstrap problem. `after_connect` checks only the effective server/session policy, identity/database/search_path; no runtime connection may change relation persistence or DDL. Runtime role must lack DDL/ALTER privileges; administrative changes require offline exclusion and revalidation. Existing write setup round-trip for `lock_timeout` also reads effective policy; do not silently lower stronger synchronous_commit. Administrative changes racing a transaction are outside application proof; enforce configuration change control. A session-validation error is a policy violation, not ambiguous clinical commit.

```elixir
# Sketch, not drop-in; verify exact Postgrex/DBConnection callback signature and
# return semantics on pinned versions. Keep safe error terms (no SQL/payload logging).
def validate_session(conn, policy) do
  result = Postgrex.query!(conn, """
  SELECT current_setting('fsync'), current_setting('full_page_writes'),
         current_setting('synchronous_commit'), pg_is_in_recovery(),
         current_setting('transaction_read_only'), current_schema()
  """, [])
  require_safe_settings!(result.rows, policy)
  :ok
end
# Compose after_connect with existing options; no unvalidated replacement conn.
# On a write transaction, reuse lock_timeout setup round-trip:
@write_setup """
SELECT set_config('lock_timeout','750ms',true),
       current_setting('fsync'), current_setting('full_page_writes'),
       current_setting('synchronous_commit'), pg_is_in_recovery(),
       current_setting('transaction_read_only'), current_schema()
"""
# read tx does not need to change commit mode or do unnecessary write setup.
# Read tx that uses FOR UPDATE / side effects must use write API.
```

Use server setting SQL values as strings and `pg_is_in_recovery` boolean, test role/session overrides (`ALTER ROLE ... SET`, startup options, `SET LOCAL` in a dedicated fixture). No arbitrary SQL supplied by caller; all internal code must not change `synchronous_commit` after check. Ensure `SET LOCAL` rollback resets lock_timeout. `query!` durability setup failure aborts without mutation. Read-only offline inventory connection can use read-only transaction but must read exact primary state in selected recovery mode. No claims based on local fsync on remote storage that lies about flush. Database WAL and native root may share storage failure domain; D1 remains explicit.

## 3.3 Transaction outcome contract

| Result | Proof | Action |
|---|---|---|
| `{:ok, result}` | Postgrex normal commit return with validated durability | may acknowledge if all other physical/clinical predicates hold |
| `{:error, {:not_submitted, reason}}` | no application callback/effect sent; checked-out boundary or positive pre-effect proof | bounded retry if idempotent; no custody poison |
| `{:error, {:rollback, kind, sqlstate}}` | transaction driver positively returned rollback; actual SQLSTATE mapped | only contention/serialization retry if policy allows; constraint conflict is business outcome, not busy |
| `{:error, {:rejected, domain_reason}}` | explicit application rollback or admission refusal | show reason or retry according to explicit policy |
| `{:error, :commit_unknown}` | callback may have executed and no positive commit/rollback result | do not ACK, query durable identity; no replay of non-idempotent effect |
| `{:error, :durability_policy_violation}` | connection/tx validation failed before mutation | readiness/health failed; no new work |

A `DBConnection.ConnectionError` can be raised on pre-checkout queue:false saturation or after executing SQL. Do not classify by exception type or parse driver message. Use pinned explicit checkout/run boundary if verified; otherwise track callback entry in caller-local ref (not global ETS); a proven not-entered callback means no application DML, even if driver BEGIN outcome ambiguous. Once callback entered, no commit/rollback assumption unless driver normal return proves it. Exception during initial safe-setting SELECT before any application DML is classified as not_submitted; explicit unsafe setting is durability_policy_violation (rollback before entry); do not claim backend quiescence. DBConnection owns its connection cleanup. Since SQL permits are removed, there is no shadow custody that must prove backend death. Transaction result is about application effects, not physical resources. If a process dies and no reply survives, recovery always queries durable state.

```elixir
# Skeleton: exact driver return/throw semantics to be proved by T12-T15.
def transact(%DB{lane: lane} = db, mode, fun, opts) do
  ref = make_ref()
  Process.put(ref, :before_callback)
  try do
    result = Postgrex.transaction(db.pool, fn tx ->
      # Setup has not submitted application DML. A policy rejection is an
      # explicit rollback with :durability_policy_violation.
      if mode == :write, do: assert_write_setup!(tx, db.durability_policy)
      Process.put(ref, :entered)
      try do
        fun.(tx)
      rescue
        e in Postgrex.Error ->
          # sqlstate must use pinned pg_code string / documented mapping.
          Postgrex.rollback(tx, {:sql_rollback, classify(e), sqlstate(e)})
      end
    end, bounded_options(lane, opts))
    normalize_driver_return(result) # preserve explicit setup-policy rollback
  rescue
    _ in DBConnection.ConnectionError ->
      if Process.get(ref) == :before_callback,
        do: {:error, {:not_submitted, :unavailable}},
        else: {:error, :commit_unknown}
  catch
    :exit, _ ->
      # Do not swallow owner-death exits; only handle explicit driver call exits
      # using the pinned contract. Unexpected exits propagate to OTP.
      classify_driver_call_exit!(Process.get(ref))
  after
    Process.delete(ref)
  end
end
```

The code is deliberately not pretending every exit is catchable or rollback proved. Verify driver callbacks execute in the caller process and that `rollback` returns the expected term; if not, implement stage tracking using explicit checkout and a local instrumented callback with positive proof. Do not trap a shutdown signal and continue. Preserve domain abort reasons from `S.abort(tx, reason)`. SQLSTATE map: `55P03` lock_not_available, `40001` serialization_failure, `40P01` deadlock_detected are potentially retryable *known rollback*; `23505` unique_violation, `23514` check_violation, FK, trigger errors are explicit domain/invariant conflict, not retryable load; `57014` query_canceled needs proven rollback; `08xxx` connection exception after submission is unknown; other fatal settings/schema/permission codes require alert. Postgrex `error.postgres[:code]` is atom (e.g. `:lock_not_available`), `[:pg_code]` is SQLSTATE string on pinned version to verify. No blanket `{:database_busy, _}`. Audit `rg 'database_busy|control_class|acquisition_ids|control_ids|\.admission|Postgres\.pool'` and raw `Postgrex.query`/`S.rows` mutation calls. Change `ControlRetry`, `AcquisitionIngress.effect_cause`, `AcquisitionManifest.reserve_settlement`, DeviceSocket/LiveView and all APIs/tests in same commit; no legacy tuple adapter. Ensure `DeviceSessions.enroll` and any standalone INSERT through raw rows become explicit durable tx; schema DDL and offline inspection explicit exceptions, not runtime raw pool bypass.

## 3.4 Direct schema contract

Edit the single `core/store/priv/sql/001_schema_v3.sql` baseline in place; update revision/checksum/fingerprint and package pins in the same coherent change. Fresh empty install is the only deployment target. No additional version transition scripts, data transformations, or old schema readers. SQL fragments are conceptual DDL; adjust actual data types/constraint names from source, do not paste into running database. Keep immutable triggers and source uniqueness unchanged.

```sql
-- Include in the single authoritative CREATE TABLE acquisitions.
artifact_key text NOT NULL UNIQUE CHECK (artifact_key ~ '^[0-9a-f]{64}$'),
-- Use DB clock. Conceptual DDL.
settlement_next_due_at timestamptz,
settlement_failures integer NOT NULL DEFAULT 0 CHECK (settlement_failures BETWEEN 0 AND 1000000),
settlement_failure_class text CHECK (settlement_failure_class IN
 ('capacity','contention','dependency','work_started','interrupted_worker',
  'unknown_reconcile','integrity','operator_retry_required')),
settlement_run_id text,
-- constrain run token shape to the actual S.nonce() format; token is not a lease.
CREATE INDEX settlement_due ON acquisitions (settlement_next_due_at, id)
 WHERE state IN ('settlement_pending','finalizing') AND settlement_run_id IS NULL;
CREATE INDEX capture_expiry_scan ON acquisition_sessions (authority_state, id);
-- tune actual expiry predicate indexes from EXPLAIN under realistic history.
-- Device commands, within actual command table:
request_id text NOT NULL,
UNIQUE (acquisition_id, request_id)
-- Delivery attempts: extend stage/outcome pair constraints and unique stage;
-- settlement provenance required, original token NOT NULL, immutable history.
```

Settlement constraints: only pending/finalizing may have a run token; a non-null token means durable launch armed, class `work_started`, non-null due time; no new scheduler selection while token exists. Runnable pending/finalizing without token have non-null due. Parked interrupted-work row has class `operator_retry_required`, null due/token, unchanged clinical phase and active-profile ownership. Sealed/terminal integrity states have null due/token; repair of an existing frozen verification block uses exact frozen identity. Clear token and adjust class/due in the same row transaction as promotion or conclusive retirement. `verification_attempts` retains its 0..2 bound and counts only confirmed deterministic repairable frozen-verification failures; conclusive nonrepairable integrity contradiction blocks directly without consuming a retry budget. `settlement_failures` counts consecutive interrupted/uncompleted armed starts, not capacity refusal; saturation before addition. Arm before any physical work, not after freeze. See 05 for exact transition guards and lost reply handling. Due is scheduling only, never proof of custody or authority. Arm sets due at the actual counted interrupted backoff (15s first, 60s second/third); no work/retirement budget added. `Settlement.stop/4` must charge `operator_stop` to `:settlement`, not the ordinary evidence allowance; qualify closure reserve for legitimate worst-case transition (05). Audit every transition into a terminal/blocked state against the due/token CHECK. `block_acquisition/3` under row lock explicitly sets `settlement_next_due_at=NULL, settlement_run_id=NULL, settlement_failure_class='integrity'` only for an unarmed conflict (or run-owner conclusive retirement transition with exact token). An externally requested block during an armed run leaves its token/phase intact and relies on the already-projected failed terminal evidence, which finalizer/cold recovery must resolve before freeze/promotion or retry. Do not clear someone else's live run to satisfy the CHECK. Update ingress to handle positive and unknown outcomes rather than ignore them. See 05.1 and T205–208.

**Stored artifact identity, not an expression index.** PostgreSQL 18 marks `convert_to(text,name)` STABLE, not IMMUTABLE; the suggested `encode(sha256(convert_to(id,'UTF8')),'hex')` index fails DDL validation. Use the NOT NULL UNIQUE constrained field in the baseline, computed using existing `MedEx.Serialization.sha256(id)` on validated UTF-8 acquisition identifier. The UNIQUE constraint already creates the lookup index; no duplicate index or extension. Both actual source INSERTs must be changed: `AcquisitionSessions.insert_acquisition!/7` (including browser/device reservation) and `Records.insert_decision/2` (linked repeat). Never accept artifact_key from client input. The existing `immutable_source_identity()` trigger's acquisitions tuple must include NEW/OLD.artifact_key. It must remain immutable from reservation onwards. Existing paths remain `acquisitions-v4/<lowercase sha256(id)>`; never trust a DB string as a path without checking syntax and recomputing the canonical hash.

```elixir
# Direct shared Store helper; pure derivation, no DB or file IO.
def artifact_key(id) do
  true = identifier?(id)
  MedEx.Serialization.sha256(id)
end
# In each INSERT: add artifact_key to columns, $7 to values,
# and artifact_key(id) to params; repeat uses p.repeat_id.
# SQL recovery page selects id, artifact_key, state and required identities.
# Reverse lookup: SELECT id,... FROM acquisitions WHERE artifact_key=$1
# then require artifact_key == artifact_key(id) before any filesystem access.
```

The regex/uniqueness/immutability constraints alone do not prove correct derivation; startup and full inventory verify key equality for EVERY row, including rows legitimately lacking a directory. Reject wrong key even if there is a matching directory; never adopt it. Test both inserts, conflict/replay and parent-linked repeat, malicious mismatched 64hex key, update trigger, unique index and exact canonical path. Direct inserts in integration fixtures must compute key through the same helper; negative tests may deliberately insert wrong derived key in isolated fixture to prove detection. Audit all SQL and any seed/example inserts, `AcquisitionManifest.acquisition_dir`, DeviceRootLock path checks and recovery/catalog; use same canonical derivation, no format fork. No pgcrypto, no fake immutable SQL wrapper. Inventory includes `artifact_key` as an immutable semantic column and validates derivation independently.

Manual request ID derives directly into existing evidence primary key from canonical domain-separated array `["medfabric.manual.v3", encounter_id, authenticated_actor_id, request_id]` hashed by existing SHA-256 serialization. No raw client key as global primary key, no extra manual column. Validate bounded key and stable actor/encounter representation; replay checks stored actor/encounter and logical inputs before first-insert time. Command retries lock encounter/acquisition/session in existing snapshot order *before* lookup; compare actor, target/op/gain under lock, replay even if phase changed subject to read authorization. Review remains one-per-source. Outbox immutable settlement stage must follow result, copy original claim token, reset retry execution budget only on dispatch-allowed proven noncommit (08). Update schema revision/fingerprint/bootstrap SQL SHA-256, `MedFabric.Exam.Application.@asset_hashes`, tests/examples and package pins together. Keep the existing bootstrap function name `migrate/2` only as the single-baseline install/validate entrypoint, not a version conversion system. No fallback parser or parallel schema.

### Direct interface inventory (one coherent build)

Replace `Postgres.transaction/3` contract with the typed `Postgres.write/read` entrypoints and their single internal transact implementation (03.3); no old `transaction/3` compatibility clause. Update all `S`/Store/Exam/Interop/test/example call sites to the new error taxonomy and typed lanes. `DeviceCommands.request/6` is the only command request interface, `Settlement.expire/3` the only expiry transition (delete finish_expiry), `MedEx.Storage.File.install_immutable/4` the only public immutable publication helper, and `MedEx.CanonicalJSON.decode/2` takes explicit limits. Update all direct, delegated and dynamic references, doctests, examples, detached package pins and fixtures in the same candidate. No old arities, deprecated tuple format translations, two metadata parsers or compatibility façade. Keep existing bootstrap SQL file name and checksum field (`migration_sha256` is existing schema metadata, not version-upgrade work). Update schema and actual `@asset_hashes` from changed bytes in the same commit; verify hashes in fresh and detached installed tests. T184,T192.

## 3.5 Proof of concurrency replacement

Required staff review artifacts: old/new lock graph, all mutation callers with lane and retry rules, SQL `EXPLAIN` for expiry and due scan at maximum supported history, test with >65/1000 historical acquisitions, saturated ordinary pool plus urgent expiry, killed caller before checkout/during tx/after commit, concurrent encounter closure/admit, grant revoke/heartbeat, projection after expiry, duplicate review/command/manual. Prove no transaction is held across physical or HTTP calls. A dedicated urgent pool does not make SQL locks preemptible: test 750ms lock timeout, release holders, fair retry; alert on repeated missed deadlines. An urgent operation requiring more than budget should set compact durable authority state first and let paged work continue. No claim of unlimited urgent throughput; measure end-to-end stop latency.
