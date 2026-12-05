# Private native Store

`mf_store` 0.6.0 is a private source component of public `mf_exam` 0.6.0. It
maintains clinical authority, immutable native evidence and external-effect
accounting in PostgreSQL. Reusable operations receive an explicit database or
transaction handle.

## Current baseline

`Postgres.migrate(db, deployment_uuid)` installs only
`priv/sql/001_schema_v3.sql`, transactionally under the advisory migration lock scoped to the schema OID,
in a genuinely empty schema. Existing schemas must match the revision, exact
migration checksum, schema fingerprint and immutable deployment UUID. Partial,
changed, older or extra-table namespaces are rejected. No migration chain,
legacy reader or automatic cleanup is shipped.

An Exam database handle identifies its concrete pool and control or effect lane. Exam injects the acquire/release admission functions; Store does not depend on the root owner's message protocol. Control transactions reserve root-owned permits before checkout;
encounter-wide scopes preselect and atomically reserve the exact bounded
acquisition set, then recheck it under the encounter lock. The fixed control and
effect pools cannot borrow each other's connections. Lock waits, checkout and
transaction outcome waits are bounded. If connection check-in is uncertain, a caller timeout does not release its
permit.

## Acquisition facts

| Owner | Durable responsibility |
| --- | --- |
| `Encounters` | Membership, browser sessions, closure and export configuration |
| `DeviceSessions` | Credential identity and current clinician grants |
| `AcquisitionSessions` | Admission, exact protected scopes, durable receipts, phase and one frozen input |
| `MeasurementEvents` | Canonical event identity, exact retries and final inventory |
| `DeviceCommands` | Exact command fingerprints, bounded results and closure of pending outcomes |
| `Records` | Manual evidence, exact review replay, native decisions/observations and atomic intents |
| `Deliveries` | Pinned mapping/destination, claims, dispatch, confirmation and unresolved remote effects |
| `Recovery` | Bounded authoritative inventory, checksums and exact restore reconciliation |

Staging never enters Store. `authorize_effect/6` checks one immutable operation
and prior receipt under a short locked authority snapshot. Its transaction ends
before the transaction-free `Postgres.effect_probe/2` and SDK submission. The
original monotonic cutoff includes checkout, lock and probe time. A later short
`project_effect/4` transaction records conclusive durable evidence, including
historical evidence after authority expires when settlement rules permit it.
Every SDK open, checkpoint, terminal and recovery barrier runs outside SQL.
Historical synchronized bytes may outlive SQL rollback and require SDK recovery. Receipt rows contain exactly the durable nine-field value.
A recorded terminal has a receipt, status and reason but no published index.

`settlement_pending` rejects new ordinary source facts. The host settles old
effects and stores one immutable canonical input, then moves to `finalizing`.
Byte/row accounting charges actual canonical payloads and fixed row overhead,
reserving closure headroom. Frozen input is capped at 16 MiB, source events at
4,096 and facts/commands at 16,384, with bounded attempts and selected probes.
Terminal index bodies are excluded from the input to avoid duplicating verified
output. Frozen source evidence cannot be rewritten by heartbeat, retries,
clock observations, command outcomes or later transport responses.

A verification attempt reads the frozen snapshot outside SQL. One
compare-and-set checks the current root incarnation, phase, freeze identity and
digest, exact receipts and installed index/manifest proofs before promotion. The only persisted publication is
the resulting sealed manifest. There is no manifest staging table or transport
observation audit stream. Verification retries name the same frozen input.
Resource refusals share the same persisted two-attempt ceiling as verification
starts. Exhaustion before freeze becomes `integrity_blocked` with the explicit
`settlement_resource_capacity` reason; after freeze it becomes
`verification_blocked`. Only the exact frozen digest authorizes a retry.
Uncertain physical cleanup keeps the root worker and effect gates unavailable.

## Native acceptance and delivery

Evidence foreign keys include encounter and exact digest. Manual evidence and
acquisition evidence are mutually exclusive. Review identity binds actor,
request and content; an exact authorized replay returns its original outcome.
Closure prevents a new decision. Native review, all selected observations and
pending delivery intents commit in one transaction without destination or FHIR
dependencies.

External preparation and dispatch preserve canonical resource bytes, mapping
version, destination, external identifier and attempt history. Confirmation is
monotonic. A timeout or one matching remote record cannot erase an outstanding
unsafe sender. Recovery must account for later native and remote effects beyond
a restored database cut point; it does not reconstruct clinical authority from
untrusted files or Boolean operator assertions.

## Verification

Run unit tests and `mix test integration` against a dedicated disposable real
PostgreSQL instance, then compilation with warnings as errors, strict Credo,
Dialyzer and ExDoc. Exercise rollback after physical durability, frozen phase
mutation denial, exact promotion, concurrent urgent control, native atomic
review and restore accounting. The independent clinical-core consumer must also
pass with real destination behavior. Missing required service prerequisites are
failures in an explicitly selected qualification lane.

**License:** [MIT](LICENSE).

## Lock order and policy ownership

The `AcquisitionSessions` facade delegates to `Authority`, `Effects`, `Attempts`
and `Settlement`; pure `Policy` predicates interpret locked phase snapshots.
Store remains the SQL owner. The SQL schema and receipt are revision 3; technical storage and acquisition manifests are revision 4.

| Operation | Locks, acquired in order |
| --- | --- |
| Authorize | Encounter SHARE; acquisition SHARE; session SHARE; source grant/credential or browser session SHARE; exact attempt UPDATE |
| Heartbeat | Encounter SHARE; acquisition SHARE; session NO KEY UPDATE; source authority SHARE |
| Projection | Acquisition UPDATE; session SHARE with unfrozen check; exact attempt UPDATE |

Read-only encounter checks never take UPDATE, and authority columns are never
protected only by KEY SHARE. `record_receipt/4` first discovers the immutable
parent without a row lock, then takes acquisition/session/attempt locks in the
same order as settlement. Callers that mutate evidence enter a write or settlement
scope; they do not upgrade a shared acquisition lock after locking an attempt.

`ControlRetry` retries a conclusively rolled-back SQLSTATE 55P03 once within the
original phase deadline. Successful renewal followed by failed command polling
retries only the poll. Unknown commit or connection cleanup never triggers blind
retry or releases an uncertain control permit.
