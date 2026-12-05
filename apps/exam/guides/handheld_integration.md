# Handheld integration

Exam 0.6.0 and Handheld 0.6.0 use `medfabric.acquisition.v3` and SDK API
revision 3.
The binary sample frame remains MEX1 revision 1 with its fixed 48-byte header.
No older control, schema, artifact or spool reader is retained.

## Admission and source identity

Enroll device credentials and grant a clinician-authorized encounter/profile/site
through explicit Store database operations. A TLS device control connection
admits the exact principal, boot identity, source descriptors and requested
profile. The allowed profiles are `paired_exam` (audio plus ECG) and
`plx_spot_check` (events only). Browser creation is independently authorized but
then enters the same acquisition protocol. One active acquisition per encounter
and profile is enforced transactionally. Each artifact root separately admits
one active source acquisition and at most two native writers for it; distinct
profiles do not bypass this capacity limit.

The host returns a lease/generation bound to a fresh connection incarnation.
Every consequential response carries its operation identity and complete binding.
A durable receipt is historical evidence; it cannot renew a lease or make a
superseded socket current. Heartbeat/command grants use the outstanding nonce and
poll-start monotonic budget. The independent heartbeat path continues while a
waveform uploader stalls during capture. Once finalization begins, the source
polls the same finish operation at least one second apart and stops heartbeat,
clock and measurement mutation. Read-only final status remains bound to current
credentials and the current connection, without renewing capture authority.

## Durable waveform path

The common `MedFabric.Exam.AcquisitionIngress` owns each stream effect gate. It
takes that gate before the Store transaction/advisory scope, reserves a fenced
attempt, recovers the actual predecessor and uses the sole MedEx StreamWriter.
Staging is pure and SQL-free. The host's 250 ms oldest-pending schedule or
pressure drain enters a newly authorized exact checkpoint. Only successful physical durability and SQL projection advance the
nine-field acknowledgment. Unknown journal or SQL outcomes retire the writer;
a successor requires proof of worker and OS quiescence.

Both source and host obey negotiated slot/byte credit. Maximum-payload frames,
source gaps and exact retries consume their defined resources. The Handheld
spool persists exact acknowledgment bytes before deleting covered records;
reclaim work is proportional to newly covered records. An invalid receipt cannot
partially delete or release anything. Reconnect verifies retained contiguous
coverage, actual receipt progression and the authenticated new binding before
replacing old local state.

## Measurement events and clinical selection

PLX transport contains canonical SDK `MeasurementEvent` values. Domain validates
the exact raw indication, metric values, device status, measurement time,
availability time and source provenance. A spot-check collection does not allocate a waveform writer. The manifest freezes the event inventory.

A clinician chooses the exact event and one or both eligible metrics. Native
acceptance of all selected metrics is atomic: an invalid second metric rolls
back the whole decision. A later mapping failure can block only delivery while
leaving the accepted native facts intact. SpO₂ uses exact decimal arithmetic and
the native 0–100 range; pulse is nonnegative and is not capped at 100. Unknown or
special values/status/time are not silently converted into eligible observations.

## Optional live monitoring and commands

The raw source owns recording bytes. Software monitor gain applies only to a
derived monitor branch. The bounded latest slot and monitor ledger may fail
without changing raw output. Commands record exact command ID/fingerprint, boot,
generation, epoch and application coordinates; a setting alone is not evidence
that a particular command ran. An uncertain outcome is recorded as unknown and
requires readback, not blind mutation replay.

Live ECG publication occurs after authoritative commit and tolerates missing or
replaced ETS state. Preview is a separate process with no database/artifact
credentials, exact source-indexed replaceable feed slots and bounded source/viewer resources.
Feed and signaling owners have independent grants and deadlines. Preview uses
a short-lived actor/session/source capability renewed only after a fresh
authority check.

## Qualification

Use the Handheld source/spool/transport/monitor tests, Exam common acquisition
integration tests and native driver. Cover revoked/replaced authority, malformed
control and frames, PostgreSQL loss before/after journal sync, delayed historical
ACK, checksum corruption, ACK/reclaim crash, terminal install recovery, source
reset/gaps and actual monitor kill/stall/trace. Run real service/TLS/browser/native
fault phases separately from both 1,740-second clean ext4 soaks. Keep exact bytes,
source hashes, clocks, bounds and reclaim metrics; never infer success from a
connected socket or a running process.

## Wire ownership and finalization

`apps/exam/test/fixtures/acquisition_v3.json` defines both directional field inventories;
`acquisition_vectors_v3.json` supplies shared canonical and rejection cases.
Exam and Handheld each use a small role-specific codec. Source requests cannot
encode host replies, unknown keys and duplicate JSON fields are rejected, and
counter strings retain their full uint64 identity. Persisted successor and
sample-end values must also fit PostgreSQL signed bigint.

Hello caps offered credit at 32 operations for Handheld and 28 for the browser.
Stream open caps both at the writer's 16 pending operations and 262,144 encoded
bytes, or at a lower negotiated limit. Frame/gap operation identity, semantic
fingerprint and exact covered cursors control release. An
unsolicited durable checkpoint does not invent an operation ID. A gap retains
its own exact operation identity until committed. `stream_closed` carries the
terminal receipt and reason with zero credits; it does not carry an index.
`sealed` carries the final manifest digest and acquisition disposition.

Each audio/ECG profile lasts at most 1,800 seconds and admits at most 32 source
attempts plus one closure attempt. Native byte, frame, journal and index budgets
are enforced before storage work. A source retry cannot reuse a retired attempt
within the same generation. Successor preparation references the exact verified
predecessor chunk boundary outside SQL, without historical copies or links.
Warm root-bound retirement proofs avoid confirmed payload reads and syncs;
cold startup or mutation requires full independent verification. Identity
publication still requires fresh authorization before SQL-free physical work.

## Local open budgets and lock-free I/O

Handheld's session owner derives one local open cutoff before spawning transport
work, bounded by remaining authority and the six-second request allowance.
Connect, TLS upgrade, request, reply and spool activation all check that cutoff.
Workers report typed outcomes; only the session owner chooses a new generation
or retry. Exam independently derives its cutoff from verified database authority
and its local request cap. The unchanged acquisition-v3 wire carries no duration
field and machines never compare monotonic timestamps.

The root serializes takeover and retirement before waiting. Short Store
authorization and post-barrier projection transactions surround storage work;
no SQL lock spans writer open, checkpoint, terminal or settlement I/O. A
completed 55P03 rollback permits one retry of only the failed control phase.
An unknown outcome requires reconciliation, and a delayed open/ACK cannot
activate old spool state or reclaim pending records.
