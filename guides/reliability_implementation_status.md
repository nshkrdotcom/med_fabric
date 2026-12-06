# Reliability obligation ledger — partial candidate

> **2026-12-06 candidate update:** Current coordinated targets are MedEx 0.7.1,
> Opus 0.4.1, RTC 0.3.3 and Fabric 0.6.1. Historical versions and results below
> describe the earlier snapshot; they do not qualify this candidate. See 0021
> and the current release matrix for implementation and qualification status.

Release blocked. This ledger inventories the complete obligation identifiers from the normative specification in `reliability_specification/`; it does not assert that the complete specification has been reviewed or implemented. Existing baseline mechanisms are not counted as new closure. Every runtime acceptance case is NOT RUN for this candidate.

Status terms: **Incomplete** means required source or proof is not established; **Implemented; runtime verification pending** is used only for narrow changed behavior, not the whole obligation. Physical and empirical evidence is blocked by unavailable qualified equipment/runtime. No case is marked passed.

## Findings

| ID and finding | Source disposition |
|---|---|
| R01 — Durable SQL commit is an implicit assumption (P0, D/R) | Incomplete — required source reconciliation and independent proof not established. |
| R02 — SQL permits leak, bypass and permanently cap historical encounters (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R03 — Transaction errors collapse contention, invariant violations and ambiguity (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R04 — Maintenance claim can remain forever or be released without effect proof (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R05 — Verification custody, dead workers and sticky consumer flag (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R06 — Resource reservations leak after safe refusal and timer retirement (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R07 — Source admission reservation and cold reconstruction are incomplete (P0, D/R) | Incomplete — required source reconciliation and independent proof not established. |
| R08 — Fragmented root lock protocol and duplicated guardians (P1, D) | Incomplete — required source reconciliation and independent proof not established. |
| R09 — Expiry churn starves live sessions, wrong per-ID test and split terminal facts (P0, D) | Incomplete — Settlement operator_stop reserve charging corrected; expiry and conflict scheduling incomplete. |
| R10 — Finalization prefix starvation and terminalization of infrastructure refusal (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R11 — Whole-deployment catalog cap permanently bricks startup/maintenance (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R12 — Restore inventory omits authority and LSN alone is not cut proof (P0, D/R) | Incomplete — required source reconciliation and independent proof not established. |
| R13 — Startup fail-closed ordering is sound; installed recovery entry is incomplete (P1, K/L) | Incomplete — required source reconciliation and independent proof not established. |
| R14 — Handheld identity and admission precede exclusive custody (P0, D) | Incomplete — required source reconciliation and independent proof not established. |
| R15 — Handheld continuation depends on invocation/service and exit semantics (P1, L/R) | Incomplete — required source reconciliation and independent proof not established. |
| R16 — Browser capture is intentionally interruptible; lost creation reply needs clear status (P2 L; P1 R for ambiguity) | Incomplete — required source reconciliation and independent proof not established. |
| R17 — Single review per source is enforced; lost reply UX and manual creation need distinct treatment (P1, D/R; K for uniqueness) | Incomplete — required source reconciliation and independent proof not established. |
| R18 — Device commands lack caller idempotency and unresolved readback interlock is implicit (P1, D) | Incomplete — required source reconciliation and independent proof not established. |
| R19 — Immutable installs do not check close before publication (P1, D/R) | Incomplete — Shared checked-close installer plus spool staging changes; full ownership and fault handling incomplete. |
| R20 — External stat/helper lifetime on hot path and allocation scans (P1, D/R) | Incomplete — Native descriptor offset precheck only; hot-path external stat remains. |
| R21 — FHIR lease lacks end-to-end deadline and claim time is stale (P1, D/R) | Incomplete — required source reconciliation and independent proof not established. |
| R22 — Unqualified unknown delivery cannot be resolved with existing settled outcome (P1, D) | Incomplete — required source reconciliation and independent proof not established. |
| R23 — Preview optional admission leaks root slot and quarantine can exhaust sidecar (P1, D/R) | Incomplete — required source reconciliation and independent proof not established. |
| R24 — Canonical parser total/object bounds and counter domains mismatch (P2, D/R; P1 for accepted input) | Incomplete — Bounded canonical decoder and counter fixes; exact maxima and end-to-end tests incomplete. |
| R25 — Example host poisons on any open error and lacks demonstrated successor recovery (P2, D/L) | Incomplete — required source reconciliation and independent proof not established. |
| R26 — Predecessor and terminal reserve are documented finite limits (P2, L/K) | Incomplete — required source reconciliation and independent proof not established. |
| R27 — Operational visibility and physical service budgets need a verified contract (P1, L/R) | Incomplete — required source reconciliation and independent proof not established. |
| R28 — Release evidence is open, not proof of failure-free installed operation (P1 release gate, L) | Incomplete — required source reconciliation and independent proof not established. |
| R29 — Destructive media loss and actual peripheral replay are product boundaries (P1 release decision, L) | Incomplete — required source reconciliation and independent proof not established. |
| R30 — Preserve pure functional and clinical evidence boundaries (K) | Incomplete — required source reconciliation and independent proof not established. |

## Work packages

| WP | Status |
|---|---|
| WP0 | Incomplete — full lock graph, pinned driver/HTTP/OTP experiments not completed. |
| WP1 | Incomplete — decoder, installer and offset subset changed; root scope, checked retirement, sealed layout and H1 boundary work remain. |
| WP2 | Incomplete — stop reserve and watermark changes only; typed lanes, durability checks, schema and all coupled callers remain. |
| WP3 | Incomplete — bounded manifest/recovery decoding and publication only; lifecycle, recovery, finalizer and maintenance redesign remains. |
| WP4 | Incomplete — spool publication, decode, counter changes; identity, browser reload and command/review idempotency remain. |
| WP5 | Incomplete — Preview claim decode only; FHIR and sidecar ownership redesign remain. |
| WP6 | Incomplete — version alignment, static audit, ledger and handoff; actual qualification blocked. |

## Integration boundaries

See normative 14.1 for all source anchors, 14.2 for caller/result obligations and 14.3 for review gate. All boundaries below remain incomplete; existing implementations cannot be inferred to fulfill the target by matching a name.

| Boundary | Status |
|---|---|
| `Postgres.write` | Incomplete — target contract not established. |
| `RootAuthority.request/check` | Incomplete — target contract not established. |
| `RootAuthority.begin_consumer/finish_consumer` | Incomplete — target contract not established. |
| `Storage.File.close` | Incomplete — target contract not established. |
| `StreamWriter.retire` | Incomplete — target contract not established. |
| `DeviceRootLock.reset_for_recovery` | Incomplete — target contract not established. |
| `Settlement.begin_settlement_work` | Incomplete — target contract not established. |
| `AcquisitionManifest.run` | Incomplete — target contract not established. |
| `Journal.fold` / `Storage.File.inspect_sealed_layout` | Incomplete — target contract not established. |
| `DeviceRootLock.bind_runtime` | Incomplete — target contract not established. |
| `Settlement.block_acquisition/3` | Incomplete — target contract not established. |
| `Deliveries.before_dispatch` | Incomplete — target contract not established. |
| `Deliveries.settle_attempt` | Incomplete — target contract not established. |

## Consolidated decision and proof checklist

| Check | Requirement (normative assessment) | Status |
|---|---|---|
| A01 | Greenfield: zero production data and users; empty baseline only. Remove every version-transition procedure, mapping/backfill, trigger suspension, preservation/conversion fixture, and downgrade choreography. | Incomplete — source or required evidence not established. |
| A02 | Edit `001_schema_v3.sql`, immutable spool format and browser assets directly; update SQL hash/fingerprint and asset pins together. Do not freeze hypothetical deployed versions. | Incomplete — source or required evidence not established. |
| A03 | D1: local crash/power-loss RPO 0 only for acknowledged data on qualified storage; no synchronous multi-node replication. | Incomplete — source or required evidence not established. |
| A04 | D1 day-two: initially daily or end-of-session verified coordinated off-host backups. Nominal cadence is not a guarantee when a job fails; actual cut age defines site-loss exposure. | Incomplete — source or required evidence not established. |
| A05 | D2: interruptible browser, unknown unsent tail explicit, no IndexedDB or Web Locks; use qualified durable source when browser loss unacceptable. | Incomplete — source or required evidence not established. |
| A06 | D4: conditional auto retry/confirm only after destination-specific atomic identifier uniqueness qualification. Unqualified unknown requires authorized positive exact remote proof; no empty GET inference. | Incomplete — source or required evidence not established. |
| A07 | S1: exact full nonsealed startup, namespace and promoted canonical manifest/index, eligible chunk-level sealed layout and anchored terminal proof, full fold for other retained attempts, then async scrub. Full offline and on-use proof unchanged; conditional latency not equivalence. | Incomplete — source or required evidence not established. |
| A08 | H1: native identity/size/offset and sync at checkpoint; full bounded current chunk hash and one precise boundary stamp at roll/retire. No per-checkpoint stat or full rehash. Same-size corruption detection delayed, so explicitly accept latency. | Incomplete — source or required evidence not established. |
| A09 | D3 is measured tuning, not an open architectural decision. Local ext4/barriers/protected SSD; local_durable; stronger valid commit mode retained; 2+2+8 connections, initial 30/45/90s custody/shutdown/service budgets, low headroom refusal. | Incomplete — source or required evidence not established. |
| A10 | D5 real peripheral evidence deferred until physical device exists; durable interruption and linked repeat after reset, not silent continuation. Synthetic source not hardware qualification. | Incomplete — source or required evidence not established. |
| B01 | Postgrex after_connect for every real connection/reconnect plus write setup policy; accept local/remote_write/on/remote_apply, reject unsafe server/session settings and replica/read-only, do not lower stronger mode. | Incomplete — source or required evidence not established. |
| B02 | Include relation kind and relpersistence in existing schema_fingerprint at baseline bootstrap/structural recovery; all 20 permanent authority tables; no pre/post-bootstrap catalog query branch on each connection. | Incomplete — source or required evidence not established. |
| B03 | Delete SQL shadow Control permits and historical cap; 2 ordinary + 2 urgent + 8 effect, typed handles, database locks sole SQL authority. | Incomplete — source or required evidence not established. |
| B04 | Typed rollback/non-submission/policy/commit-unknown contract; set :entered only after setup and immediately before application callback. No blind ambiguous retry or obsolete tuple shim. | Incomplete — source or required evidence not established. |
| B05 | Keep exact split SQL authorization → single-use physical effect → projection and ACK. Never SQL lock across device/file/HTTP. | Incomplete — source or required evidence not established. |
| B06 | Explicit checked close and scope retirement distinguish local gate recovery from whole-domain stop; normal exit alone not proof of close. Register actual bounded workers and writer scopes; check-only caller not enlisted. | Incomplete — source or required evidence not established. |
| B07 | Whole OS stop only for unproved physical retirement, root guardian loss, interrupted post-unlink maintenance or other true custody uncertainty; independent stream continues on positively retired local unknown. | Incomplete — source or required evidence not established. |
| B08 | Root survives pool restart under rest_for_one: zero old scopes, fence and reset epoch/state before structural recovery. RuntimeSupervisor starts strictly after recovery; one_for_one runtime children, Endpoint last, one bind per epoch. No pre-ready listening gate. | Incomplete — source or required evidence not established. |
| B09 | Expiry SQL-only single terminal authority transition with clock/facts/PLX inventory; expiring scan excludes already pending, deterministic order; per-ID eligibility independent of prefix. | Incomplete — source or required evidence not established. |
| B10 | Finalization arm before physical slot/quiesce/freeze; durable run token, counted 15s/60s due backoff independent of work deadline and saturating interrupted-start count; due is not a lease. | Incomplete — source or required evidence not established. |
| B11 | Keep verification_attempts 0..2 solely confirmed deterministic repairable frozen failures; capacity/dependency refusal not integrity or retry budget; interrupted runs park explicitly after bounded starts. | Incomplete — source or required evidence not established. |
| B12 | One finalizer slot owner, separate maintenance worker; release only pre-effect refusal or positive retired result; unknown post-unlink requires cold proof. | Incomplete — source or required evidence not established. |
| B13 | Remove 256 MiB global catalog cap/full bodies/2s global limit; page identities and fetch one bounded immutable object, preserve exact native/pin proof. | Incomplete — source or required evidence not established. |
| B14 | Use stored immutable `artifact_key` (NOT NULL UNIQUE lower hex). Recompute from actual id; `convert_to` STABLE makes suggested expression index invalid. No pgcrypto or fake immutable wrapper. Both acquisition INSERTs plus trigger and fixtures. | Incomplete — source or required evidence not established. |
| B15 | `File.ls/1` bounded admitted history/entry cap, exact indexed reverse and paged forward proof; actual list allocates before cap check, so measure peak RSS, no custom enumerator. | Incomplete — source or required evidence not established. |
| B16 | All 20 tables and semantic columns (including key, credentials, revocations, attempt provenance), cluster/timeline/WAL and exact native cut. Full sealed bytes in offline restore, no structural shortcut. | Incomplete — source or required evidence not established. |
| B17 | Physical base backup only after blocked marker durable commit/readback and writer exclusion; replay excludes later current marker; restored image inherently nonwritable. | Incomplete — source or required evidence not established. |
| B18 | Handheld one immutable `identity.json` under flock before hello; exact canonical source descriptor/config fingerprint and bound boot, no alternate layout. | Incomplete — source or required evidence not established. |
| B19 | Separate immutable `source_started.json` origin_us and producer witness before dispatch; marker means may have started; frozen status does not start producer; OS one cold restart owner. | Incomplete — source or required evidence not established. |
| B20 | Existing review uniqueness preserved; authorized reload by evidence, no generic localStorage queue. Manual id canonical domain-separated hash of encounter, authenticated actor and request key, no new manual column. | Incomplete — source or required evidence not established. |
| B21 | Direct DeviceCommands.request/6 caller request key with UNIQUE(acquisition_id,request_id), lock encounter/acquisition/session BEFORE lookup; exact same intent returns original, changed conflict; unknown interlock preserved. | Incomplete — source or required evidence not established. |
| B22 | One narrow checked-close immutable installer `Storage.File.install_immutable/4`, no link before close; exact sync/link/dirsync outcome, deterministic temp cleanup. | Incomplete — Shared installer and test; actual close/physical faults not covered. |
| B23 | Remove checkpoint fork/exec and rehash; verify rolling expected active chunk hash at boundary, preserve exact stamp/handoff/cold proof. One checked boundary stamp and read FD; no stale chunk_info stamp. | Incomplete — source or required evidence not established. |
| B24 | CanonicalJSON.decode/2 direct caller-specific bytes/object/node/depth limits; uint64 protocol counters consistent with SQL/domain/JS. Pure core remains side-effect free. | Incomplete — Explicit decoder limits and counter changes; exact legal maxima unresolved. |
| B25 | Preview no root preview_slot and no new DB pool; serialize optional authorization in existing Gateway, fixed one worker only if nonblocking feed wakes require it; coalesce/drop on busy. | Incomplete — source or required evidence not established. |
| B26 | Preview whole disposable OS domain stops on unproved native retirement; existing native watcher retained, actual child reaping verified. No per-entry quarantine growth, no clinical root coupling. | Incomplete — source or required evidence not established. |
| B27 | FHIR before_dispatch checks remaining DB budget BEFORE possible_send, claim-only expiry noncommitted; recognized before_http only with positive local no-submission. Unavoidable marker-to-HTTP crash remains unknown. | Incomplete — source or required evidence not established. |
| B28 | Absolute monotonic cutoff from DB remaining lease, fixed connect settings, pool/receive/request timeout, bounded body and external retirement proof. Finch HTTP/1 request_timeout is best-effort; no assertion of hard deadline from that option. | Incomplete — source or required evidence not established. |
| B29 | settle_attempt requires terminal result, no active dispatch, original claim token, exact immutable proof and no incompatible later effect. Reset executions=0 only after all-history-safe positive noncommit. | Incomplete — source or required evidence not established. |
| B30 | Readiness systemd/exit status; optional existing sd_notify READY only after recovery; no extra listener by default. No pre-ready Phoenix. | Incomplete — source or required evidence not established. |
| B31 | Replace interfaces directly across every Mix project: Postgres typed tx, request/6, expire/3, immutable install/4, decode/2. No old arity or deprecated tuple/parser adapter. | Incomplete — Decoder and installer interfaces directly changed; other required interfaces retained. |
| B32 | Keep current source/release harness, shared flock helper only where equivalent, telemetry safe and bounded; no generic new broker or coordination subsystem. | Incomplete — source or required evidence not established. |
| C01 | Full DML graph: enumerate every explicit UPDATE/SHARE lock, DML and implicit FK lock across Store and Exam, including Authority.snapshot!, Attempts, DeviceSessions, Encounters, MeasurementEvents, Records and Deliveries; graph encounter-exclusive vs share+acquisition/session and suffix transactions, test all overlaps. No claim formal deadlock freedom from static review. | Incomplete — source or required evidence not established. |
| C02 | Actual Postgrex 0.23.0 / DBConnection 2.10.3: after_connect signature/return/reconnect, effective durability, :pg_code vs :code, queue:false before callback versus setup failure versus post-submit exit; pinned dependency and caller result test. | Incomplete — source or required evidence not established. |
| C03 | Req 0.7.5 / Finch 0.25.0: exact option forwarding and HTTP/1 best-effort request_timeout overrun, DNS/connect/headers/trickle/stall/abort; verify absolute cutoff, local teardown and remote unknown. | Incomplete — source or required evidence not established. |
| C04 | Actual Session/Spool/Paired config fields bound to identity; origin_us only producer witness, descriptors reproducible under exact invocation, no network admission before durable identity. | Incomplete — source or required evidence not established. |
| C05 | Offline backup/reconcile zero SQL writers: service stopped/cgroup retired/root custody, role/connection exclusion and authorized recovery transaction; S.writable! alone is insufficient. Verify blocked cut includes WAL and every authority relation. | Incomplete — source or required evidence not established. |
| C06 | Native helper/Opus/ex_webrtc real process reaping after service kill, no overlapping root/preview; uninterruptible syscall escalation and no false retirement. | Incomplete — source or required evidence not established. |
| C07 | Exact maximal legal parser/manifest/frozen inputs, object/node counts, uint64; independently measured RSS/latency and root directory cap; chunk-level layout result not full intermediate record/payload proof; mixed predecessor fallback RTO. | Incomplete — source or required evidence not established. |
| C08 | Real installed ENOSPC, disposable VM power-loss, complete coordinated backup restore, dual 1740s soaks and native/Chromium/TURN on final packages. Record cut, artifact hashes, independent byte/row oracle and recovery/continuation. | Incomplete — source or required evidence not established. |
| C09 | D3 freeze numeric storage/headroom/stop/deadline/backlog/RTO/scrub thresholds from measured actual maximum supported history and load; failed evidence blocks release, no nominal RPO/RTO guarantee. | Incomplete — source or required evidence not established. |
| C10 | D5 physical peripherals not yet available: record deferred explicitly; no real-device clinical use before independent HIL proof of replay/readback/reset/identity/clock and safe interruption. | Incomplete — source or required evidence not established. |
| C11 | Review all 17 Mix roots, source and detached installed packages with exact final baseline, no speculative infra or backward compatibility. Review traceability of every R finding and T case; independent staff approval required. | Incomplete — source or required evidence not established. |
| E01 | Accept sibling isolation: moving background before Endpoint as direct rest_for_one siblings would invert fault domains. Group runtime children under one_for_one after structural recovery, Endpoint last for reverse shutdown. Optional sidecar absence not failing startup. | Incomplete — source or required evidence not established. |
| E02 | Accept paired scheduler/task lifetime, with qualification: one_for_all drains task subtree before a scheduler replacement scans. Shutdown/DOWN is not actual custody proof; conservative OS stop for stranded token or unproved admitted scope remains intentional, not a claim of uninterrupted service after every scheduler crash. | Incomplete — source or required evidence not established. |
| E03 | Refine supervisor suggestion: aggregate RuntimeSupervisor restart intensity can still terminate Endpoint; outer rest_for_one restarting only last child would skip recovery. Bind actual runtime supervisor once per recovered root epoch, fence on loss and refuse same-epoch rebind; planned reset rotates epoch, normal stop does not rebind. | Incomplete — source or required evidence not established. |
| E04 | Accept deferred configured encounter opening after cold proof and run normalization. Reject broad inference that all DB writes on a failed boot are wrong: existing authorized recovery projection and exact bootstrap remain durable. No listener if configured opening fails; exact idempotent retry. | Incomplete — source or required evidence not established. |
| E05 | Accept removal of 390s artificial delay. Non-null run is sole scheduler live exclusion; arm due 15s/60s, normalize once with DB-clock counted delay, third interrupted start parks only after proof; work/retirement deadlines separate. Multiple poison rows can still hit aggregate service limit. | Incomplete — source or required evidence not established. |
| E06 | Accept deletion of per-record sealed seek mode, refine suggested preamble/segment-only proof. Existing receipt has no chunk/offset, index omits metadata-only boundaries and only identifies immediate predecessor; use bounded shared MEH4 + identity/terminal record anchor at EOF for eligible single-fence terminal streams, declared links and all segment extents. Full fold for imported/disconnected/unanchored retained attempts. No new catalog format until measured need; no actual earlier chunk SHA or interior record claim. S1 includes metadata detection latency and mixed-history RTO, not just waveform latency. | Incomplete — source or required evidence not established. |
| E07 | Accept pre-write FD position guard. The exact old test would fail for the better behavior: precheck returns not_committed/chunk_changed, zero new bytes. Preserve post-write unknown/short_write guard by moving displacement to existing before_journal_append hook after check (armed after identity open). | Incomplete — Pre-effect offset check and split tests; H1 boundary redesign remains. |
| E08 | Accept exact retirement mismatch error. `retire_with_prefix` must return chunk_changed, no prefix and checked retirement; existing same-size/warm handoff assertions remain, not a blanket no-test-edits promise. | Incomplete — source or required evidence not established. |
| E09 | Accept concrete closure-reserve defect. `operator_stop` fact must use :settlement; test ordinary-max and legitimate worst-case closure, no hard limit bypass or false stop ACK on true exhaustion. | Incomplete — Closure reserve category corrected; reserve exhaustion and retry test missing. |
| E10 | Accept terminal schedule CHECK guard, reject blind clearing of an active run. The existing ingress caller ignores block result; protected conflict already projects immutable failed terminal. Lock and verify exact identity, unarmed block clears due/token; armed returns settlement_owned and sole finalizer/cold recovery blocks after proof before promote/retry. No new conflict table/column. | Incomplete — source or required evidence not established. |

## Acceptance cases

| ID | Test / fault (normative) | Source/verification status |
|---|---|---|
| T01 | Unsafe PG startup settings off individually; session role override; replica/read-only | Incomplete; NOT RUN — target implementation/coverage not established. |
| T02 | `remote_apply` configured; local durable allowed modes; reconnect every pool conn | Incomplete; NOT RUN — target implementation/coverage not established. |
| T03 | Fresh bootstrap then unlogged required relation/fingerprint drift in disposable schema | Incomplete; NOT RUN — target implementation/coverage not established. |
| T04 | VM power cut after acknowledged SQL commit and before reply, durable policy | Incomplete; NOT RUN — target implementation/coverage not established. |
| T05 | Saturate ordinary 2 connections, repeatedly queue:false refuse surviving callers | Incomplete; NOT RUN — target implementation/coverage not established. |
| T06 | Kill caller after checkout/during tx; backend rolls back or commits | Incomplete; NOT RUN — target implementation/coverage not established. |
| T07 | Encounter with 65 then 1000+ historical acquisitions | Incomplete; NOT RUN — target implementation/coverage not established. |
| T08 | Concurrent create/admit vs encounter close at each lock edge | Incomplete; NOT RUN — target implementation/coverage not established. |
| T09 | Concurrent credential/grant revoke vs heartbeat/authorize | Incomplete; NOT RUN — target implementation/coverage not established. |
| T10 | Held row lock blocks urgent tx; release later, concurrent other encounter | Incomplete; NOT RUN — target implementation/coverage not established. |
| T11 | Runtime raw pool/mutation audit, preview pressure and urgent lane | Incomplete; NOT RUN — target implementation/coverage not established. |
| T12 | Actual pinned driver queue:false pre-checkout ConnectionError | Incomplete; NOT RUN — target implementation/coverage not established. |
| T13 | Known 55P03/40001/40P01 rollback vs unique/check/trigger/FK errors | Incomplete; NOT RUN — target implementation/coverage not established. |
| T14 | Drop socket after server receives DML and at commit reply | Incomplete; NOT RUN — target implementation/coverage not established. |
| T15 | Driver exception, owner shutdown and nested call/callback stage | Incomplete; NOT RUN — target implementation/coverage not established. |
| T16 | Maintenance DB/capacity/namespace read refusal before unlink | Incomplete; NOT RUN — target implementation/coverage not established. |
| T17 | Kill after first unlink, before dir sync or rmdir | Incomplete; NOT RUN — target implementation/coverage not established. |
| T18 | Fault directory sync/rmdir/parent sync after deletion | Incomplete; NOT RUN — target implementation/coverage not established. |
| T19 | Maintenance refuses indefinitely on unknown namespace | Incomplete; NOT RUN — target implementation/coverage not established. |
| T20 | Slow maintenance while urgent expiry/stop eligible | Incomplete; NOT RUN — target implementation/coverage not established. |
| T21 | Verification worker dies before root slot/admission | Incomplete; NOT RUN — target implementation/coverage not established. |
| T22 | Kill admitted verification worker or its scheduler | Incomplete; NOT RUN — target implementation/coverage not established. |
| T23 | Deadline while storage operation in progress | Incomplete; NOT RUN — target implementation/coverage not established. |
| T24 | Read-only RootAuthority.check caller dies/normal OTP shutdown | Incomplete; NOT RUN — target implementation/coverage not established. |
| T25 | Root/guardian/port killed, also normal exit without explicit admitted release | Incomplete; NOT RUN — target implementation/coverage not established. |
| T26 | Reserve attempt then known pre-effect open refusal (every current reason) | Incomplete; NOT RUN — target implementation/coverage not established. |
| T27 | Successor preparation succeeds then open refusal; fail during prep | Incomplete; NOT RUN — target implementation/coverage not established. |
| T28 | Timer checkpoint failure with conclusive retirement vs ambiguous retirement | Incomplete; NOT RUN — target implementation/coverage not established. |
| T29 | Writer started, projection reply lost / ingress killed before tracking completion | Incomplete; NOT RUN — target implementation/coverage not established. |
| T30 | Source socket dies pre-SQL submission and after SQL admit before confirm | Incomplete; NOT RUN — target implementation/coverage not established. |
| T31 | Root confirm fails/hello reply lost | Incomplete; NOT RUN — target implementation/coverage not established. |
| T32 | BEAM cold restart with capturing SQL row; competing different source | Incomplete; NOT RUN — target implementation/coverage not established. |
| T33 | Multiple contradictory active source rows in offline fixture | Incomplete; NOT RUN — target implementation/coverage not established. |
| T34 | Source quiescent with opening/gate but no resource entry | Incomplete; NOT RUN — target implementation/coverage not established. |
| T35 | Lock token every split point, malformed/overlong, extra bytes, exit before token | Incomplete; NOT RUN — target implementation/coverage not established. |
| T36 | Concurrent initial marker/lock creation, symlink/wrong deployment/root substitution | Incomplete; NOT RUN — target implementation/coverage not established. |
| T37 | Guardian death and port close during startup/shutdown | Incomplete; NOT RUN — target implementation/coverage not established. |
| T38 | Unresponsive helper/lock timeout (disposable OS domain) | Incomplete; NOT RUN — target implementation/coverage not established. |
| T39 | 64+ expired settlement_pending precede capturing due rows | Incomplete; NOT RUN — target implementation/coverage not established. |
| T40 | Targeted expire ID outside first page, concurrent heartbeat | Incomplete; NOT RUN — target implementation/coverage not established. |
| T41 | Crash at every expiry tx cut incl clock/interruption/PLX inventory | Incomplete; NOT RUN — target implementation/coverage not established. |
| T42 | Repeated expiry/stop/revoke on pending/sealed; lost commit | Incomplete; NOT RUN — target implementation/coverage not established. |
| T43 | Unadmitted reservation expiry with no evidence | Incomplete; NOT RUN — target implementation/coverage not established. |
| T44 | First 64 finalization IDs busy/active/unhealthy, healthy later | Incomplete; NOT RUN — target implementation/coverage not established. |
| T45 | Repeated capacity refusal/dependency contention | Incomplete; NOT RUN — target implementation/coverage not established. |
| T46 | Actual deterministic integrity contradiction vs repairable frozen failure | Incomplete; NOT RUN — target implementation/coverage not established. |
| T47 | Crash at begin verification/freeze/install/promote/commit reply | Incomplete; NOT RUN — target implementation/coverage not established. |
| T48 | Scheduler/task restart and root job cap, two slots | Incomplete; NOT RUN — target implementation/coverage not established. |
| T49 | Deadline and result races, stale monitor/ref | Incomplete; NOT RUN — target implementation/coverage not established. |
| T50 | Four or more near-limit manifest/frozen pairs and large valid history | Incomplete; NOT RUN — target implementation/coverage not established. |
| T51 | Missing promised file, same-size changed nonsealed bytes, unknown extra root/stream/fence | Incomplete; NOT RUN — target implementation/coverage not established. |
| T52 | Unpromoted manifest matching vs conflicting immutable frozen input, sealed index mismatch | Incomplete; NOT RUN — target implementation/coverage not established. |
| T53 | Ancestor-only pin, disconnected durable receipt, frozen/promoted attempt | Incomplete; NOT RUN — target implementation/coverage not established. |
| T54 | Keyset/catalog page interrupted, directory listing fails or exceeds cap, concurrent maintenance reservation | Incomplete; NOT RUN — target implementation/coverage not established. |
| T55 | All 20 tables inventory exact, mutate each formerly omitted table | Incomplete; NOT RUN — target implementation/coverage not established. |
| T56 | Change omitted columns (expiry/hash/lease/due/resource etc), normalization policy | Incomplete; NOT RUN — target implementation/coverage not established. |
| T57 | Same or larger LSN wrong cluster/timeline, older cut vs later trusted inventory | Incomplete; NOT RUN — target implementation/coverage not established. |
| T58 | Inventory frame/footer truncation, corrupt length/hash, disk full before publication | Incomplete; NOT RUN — target implementation/coverage not established. |
| T59 | Backup while active/unknown attempt, live writer, finalizer/dispatching claim | Incomplete; NOT RUN — target implementation/coverage not established. |
| T60 | Native root+PG/WAL exact coordinated restore and independently verify all rows/files | Incomplete; NOT RUN — target implementation/coverage not established. |
| T61 | Reconcile final SQL marker commit reply lost, root lock/exclusion lost mid-proof | Incomplete; NOT RUN — target implementation/coverage not established. |
| T62 | Invalid root/settings/schema/recovery failure and endpoint port inspection | Incomplete; NOT RUN — target implementation/coverage not established. |
| T63 | Kill earlier pool child; rest_for_one with :ignore schema/recovery specs | Incomplete; NOT RUN — target implementation/coverage not established. |
| T64 | Installed non-listening CLI inventory/block/reconcile, config mismatches | Incomplete; NOT RUN — target implementation/coverage not established. |
| T65 | Installed service stop/restart with grace and rate limit; kernel I/O stall fixture where feasible | Incomplete; NOT RUN — target implementation/coverage not established. |
| T66 | Two concurrent Handheld invocations before identity | Incomplete; NOT RUN — target implementation/coverage not established. |
| T67 | Kill before/after prepared file+dirsync and before first hello | Incomplete; NOT RUN — target implementation/coverage not established. |
| T68 | Host admits hello then reply lost/process killed | Incomplete; NOT RUN — target implementation/coverage not established. |
| T69 | Kill after hello/before source witness and after witness/before producer | Incomplete; NOT RUN — target implementation/coverage not established. |
| T70 | Kill after local record stage/metadata/ACK-before-unlink | Incomplete; NOT RUN — target implementation/coverage not established. |
| T71 | Frozen paired/PLX phase with exact/missing/conflicting seal+inventory | Incomplete; NOT RUN — target implementation/coverage not established. |
| T72 | OS service restart exact same config with durable started source | Incomplete; NOT RUN — target implementation/coverage not established. |
| T73 | Invalid config/identity vs known completed/interrupted terminal vs transient failure | Incomplete; NOT RUN — target implementation/coverage not established. |
| T74 | Offline authority deadline, local spool full/ENOSPC | Incomplete; NOT RUN — target implementation/coverage not established. |
| T75 | Host unreachable then recovers, generation/credential changed | Incomplete; NOT RUN — target implementation/coverage not established. |
| T76 | Browser same-page create lost reply, same request key | Incomplete; NOT RUN — target implementation/coverage not established. |
| T77 | Browser reload/crash with unacknowledged buffer or admitted creation | Incomplete; NOT RUN — target implementation/coverage not established. |
| T78 | Old page still active/new page tries resume; unauthorized status | Incomplete; NOT RUN — target implementation/coverage not established. |
| T79 | Review commit reply lost, reload and same logical choice | Incomplete; NOT RUN — target implementation/coverage not established. |
| T80 | Different choice or actor after existing review; concurrent review race | Incomplete; NOT RUN — target implementation/coverage not established. |
| T81 | Manual commit reply lost and repeated stable key at new server time | Incomplete; NOT RUN — target implementation/coverage not established. |
| T82 | Same manual key different value; concurrent same key | Incomplete; NOT RUN — target implementation/coverage not established. |
| T83 | Unauthorized manual/review/creation status lookup | Incomplete; NOT RUN — target implementation/coverage not established. |
| T84 | Command POST/LiveView reply lost, retry stable request key after generation changed | Incomplete; NOT RUN — target implementation/coverage not established. |
| T85 | Same command key differing gain/actor; concurrent request race | Incomplete; NOT RUN — target implementation/coverage not established. |
| T86 | Device apply response lost, Handheld restart durable monitor/readback | Incomplete; NOT RUN — target implementation/coverage not established. |
| T87 | Unknown readback budget exhausted, later command same target | Incomplete; NOT RUN — target implementation/coverage not established. |
| T88 | Qualified readback or durable stop after unknown, wrong boot/epoch | Incomplete; NOT RUN — target implementation/coverage not established. |
| T89 | Immutable install write or sync or close error before link | Incomplete; NOT RUN — Shared installer; sync failure test, not real close fault. |
| T90 | Link then dirsync failure, process/VM cut | Incomplete; NOT RUN — Shared installer; post-link injected failure/exact retry test, not physical crash. |
| T91 | EEXIST exact bytes vs wrong bytes/size/type/symlink | Incomplete; NOT RUN — Exact existing retry, mismatch and symlink test. |
| T92 | Temp cleanup failure after verified published final, crash leftover | Incomplete; NOT RUN — Best-effort temp cleanup; crash/failure test absent. |
| T93 | Spool record and mutable metadata rename ordering, close fault | Incomplete; NOT RUN — Spool checked stage close and immutable records; full close fault and ordering tests absent. |
| T94 | Physical ENOSPC at each write/sync/link/rename/dir sync | Incomplete; NOT RUN — Source changes only; physical fault tests not executed. |
| T95 | Same-size/inode mutation within same second before roll and retirement; existing warm/cold tests | Incomplete; NOT RUN — target implementation/coverage not established. |
| T96 | Boundary stat helper hang/partial output/exit malformed; post-sync native identity failure | Incomplete; NOT RUN — target implementation/coverage not established. |
| T97 | Kill after fsync before post-sync identity check/receipt update | Incomplete; NOT RUN — target implementation/coverage not established. |
| T98 | du/df/entry scan pressure/hang at root capacity | Incomplete; NOT RUN — target implementation/coverage not established. |
| T99 | Hot path benchmarks and warm/cold successor at qualified throughput | Incomplete; NOT RUN — target implementation/coverage not established. |
| T100 | FHIR slow connect, pool wait, headers and trickle chunks | Incomplete; NOT RUN — target implementation/coverage not established. |
| T101 | POST then GET near cutoff, response oversize and no chunk callbacks | Incomplete; NOT RUN — target implementation/coverage not established. |
| T102 | DB dispatch response latency and claim lease stale | Incomplete; NOT RUN — target implementation/coverage not established. |
| T103 | Lost before_dispatch reply, kill before/after transport invocation | Incomplete; NOT RUN — target implementation/coverage not established. |
| T104 | Remote commits after lease/worker death, lost SQL projection | Incomplete; NOT RUN — target implementation/coverage not established. |
| T105 | Unqualified unknown then exact GET match repeatedly | Incomplete; NOT RUN — target implementation/coverage not established. |
| T106 | Trusted exact remote settled proof | Incomplete; NOT RUN — target implementation/coverage not established. |
| T107 | Positive remote noncommit proof vs empty GET/timeout | Incomplete; NOT RUN — target implementation/coverage not established. |
| T108 | Wrong destination/attempt/fingerprint, forged proof or multiple matches | Incomplete; NOT RUN — target implementation/coverage not established. |
| T109 | Concurrent operator/worker and lost settle reply | Incomplete; NOT RUN — target implementation/coverage not established. |
| T110 | Qualified conditional destination and restore unknown attempt | Incomplete; NOT RUN — target implementation/coverage not established. |
| T111 | Kill optional SQL authorizer/caller and saturate feed slots | Incomplete; NOT RUN — target implementation/coverage not established. |
| T112 | Installed Opus child failure/parent death, forced unknown cleanup | Incomplete; NOT RUN — target implementation/coverage not established. |
| T113 | RTC native teardown failure, Feed/Registry restart active peer | Incomplete; NOT RUN — target implementation/coverage not established. |
| T114 | Sidecar absent/restarting and browser/TURN reconnect | Incomplete; NOT RUN — target implementation/coverage not established. |
| T115 | Preview repeated saturation and retirement | Incomplete; NOT RUN — target implementation/coverage not established. |
| T116 | Canonical scanner object keys/array elements/depth/total max+1 | Incomplete; NOT RUN — Pure bounds tests added; exact legal maximum proof remains. |
| T117 | Escaped strings, punctuation, unicode, empty/malformed/duplicate keys | Incomplete; NOT RUN — Escapes, malformed and duplicate test added; runtime pending. |
| T118 | 2^63-1, 2^63, 2^64-1, 2^64, leading zero/negative | Incomplete; NOT RUN — SDK/domain unsigned parsing and signed authority guard; counter tests added. |
| T119 | Device watermarks above signed max through SQL+JSON+JS | Incomplete; NOT RUN — SQL receipt watermark text readback; end-to-end JSON/JS test missing. |
| T120 | Independent signed generation/epoch boundary and successor overflow | Incomplete; NOT RUN — Counter-domain review incomplete. |
| T121 | Standalone safe preflight refusal then next open | Incomplete; NOT RUN — target implementation/coverage not established. |
| T122 | Standalone kill during admitted effect, exact cold successor | Incomplete; NOT RUN — target implementation/coverage not established. |
| T123 | Predecessor 32/33 and terminal reserve near limit | Incomplete; NOT RUN — target implementation/coverage not established. |
| T124 | Linked repeat acquisition after authorized interruption | Incomplete; NOT RUN — target implementation/coverage not established. |
| T125 | Backlog/unknown/root claim age and resource counters | Incomplete; NOT RUN — target implementation/coverage not established. |
| T126 | Persistent deterministic corruption or dependency unavailable | Incomplete; NOT RUN — target implementation/coverage not established. |
| T127 | Shutdown grace/cgroup proof and uninterruptible fixture if available | Incomplete; NOT RUN — target implementation/coverage not established. |
| T128 | Log/telemetry privacy and error taxonomy under injected failures | Incomplete; NOT RUN — target implementation/coverage not established. |
| T129 | Every Mix source root, pinned deps and architectural guards | Incomplete; NOT RUN — target implementation/coverage not established. |
| T130 | Detached/selected installed SDK and Fabric packages, hashes/asset revisions | Incomplete; NOT RUN — target implementation/coverage not established. |
| T131 | Real physical ENOSPC, disposable VM hard power cuts at named boundaries | Incomplete; NOT RUN — target implementation/coverage not established. |
| T132 | Existing 1740s dual soaks, native/Chromium/TURN and release receipt tamper/NOT RUN | Incomplete; NOT RUN — target implementation/coverage not established. |
| T133 | Coordinated restore drill on independent storage | Incomplete; NOT RUN — target implementation/coverage not established. |
| T134 | Actual peripheral reset/replay and power-loss behavior | Incomplete; NOT RUN — target implementation/coverage not established. |
| T135 | Destructive-loss and browser clinical decision gates | Incomplete; NOT RUN — target implementation/coverage not established. |
| T136 | Pure property vectors receipts/cursors/canonical bytes/clinical review | Incomplete; NOT RUN — target implementation/coverage not established. |
| T137 | Physical authorize/admit/write/project/ACK at each fault cut | Incomplete; NOT RUN — target implementation/coverage not established. |
| T138 | Immutable SQL facts/events/reviews/observations/attempts and one-review-per-source | Incomplete; NOT RUN — target implementation/coverage not established. |
| T139 | Kill scheduler after arm commit before worker spawn; lost arm reply | Incomplete; NOT RUN — target implementation/coverage not established. |
| T140 | Kill/OOM deterministic finalizer after slot, quiesce, freeze or promote | Incomplete; NOT RUN — target implementation/coverage not established. |
| T141 | Three consecutive interrupted starts of same oldest acquisition with other due rows | Incomplete; NOT RUN — target implementation/coverage not established. |
| T142 | Capacity and known transient refusal repeated; deterministic failure budget | Incomplete; NOT RUN — target implementation/coverage not established. |
| T143 | Stale run completion, due passes while worker still live; operator rearm wrong digest | Incomplete; NOT RUN — target implementation/coverage not established. |
| T144 | Scheduler or task supervisor death with live temporary task; direct fixture/API invocation | Incomplete; NOT RUN — target implementation/coverage not established. |
| T145 | Normal bounded recover/confirm_prefix/prepare_successor/reconcile_terminal worker exits | Incomplete; NOT RUN — target implementation/coverage not established. |
| T146 | ENOSPC/unknown stream after checked close while unrelated capture continues | Incomplete; NOT RUN — target implementation/coverage not established. |
| T147 | Writer close failure, second close, old rollover FD close failure | Incomplete; NOT RUN — target implementation/coverage not established. |
| T148 | Caller alias timeout while actual bounded worker still running | Incomplete; NOT RUN — target implementation/coverage not established. |
| T149 | Normal DOWN without proof vs abnormal DOWN after accepted retirement | Incomplete; NOT RUN — target implementation/coverage not established. |
| T150 | Read-only checks and playback timeout, concurrent reclaim | Incomplete; NOT RUN — target implementation/coverage not established. |
| T151 | Crash each pool process in rest_for_one with stale gates/resources/session/handoff | Incomplete; NOT RUN — target implementation/coverage not established. |
| T152 | Pool process death while physical worker still admitted or unlinked fixture alive | Incomplete; NOT RUN — target implementation/coverage not established. |
| T153 | Delayed old capability/timer/completion after runtime epoch change | Incomplete; NOT RUN — target implementation/coverage not established. |
| T154 | Routine individual Postgrex reconnect; dependency process crash during recovery | Incomplete; NOT RUN — target implementation/coverage not established. |
| T155 | Same-size timestamp-preserved mutation before intermediate checkpoint | Incomplete; NOT RUN — target implementation/coverage not established. |
| T156 | Pinned crypto incremental hash_final reuse and bounded boundary FD pread | Incomplete; NOT RUN — target implementation/coverage not established. |
| T157 | Post-sync FD/path identity/size mismatch and rollover close failure | Incomplete; NOT RUN — target implementation/coverage not established. |
| T158 | Mutation at roll/retire boundary, old rolled chunk, warm stamp mismatch | Incomplete; NOT RUN — target implementation/coverage not established. |
| T159 | Max chunk, paired/max concurrent capture with boundary-only rehash | Incomplete; NOT RUN — target implementation/coverage not established. |
| T160 | DB connection failure during write setup vs after callback entry | Incomplete; NOT RUN — target implementation/coverage not established. |
| T161 | Fresh schema then reconnect and offline changed relpersistence | Incomplete; NOT RUN — target implementation/coverage not established. |
| T162 | Strong operator commit mode and runtime DDL privileges | Incomplete; NOT RUN — target implementation/coverage not established. |
| T163 | Large namespace File.ls cap, extra/missing/duplicate names, symlink | Incomplete; NOT RUN — target implementation/coverage not established. |
| T164 | Large sealed history, missing metadata-only/terminal chunk, changed payload same size | Incomplete; NOT RUN — target implementation/coverage not established. |
| T165 | Attempt base backup before durable blocked commit/readback | Incomplete; NOT RUN — target implementation/coverage not established. |
| T166 | Restore physical backup and replay selected WAL; later unblocking WAL offered | Incomplete; NOT RUN — target implementation/coverage not established. |
| T167 | Same manual request key across actor/encounter plus exact repeat | Incomplete; NOT RUN — target implementation/coverage not established. |
| T168 | Two concurrent same command keys interleaved before insert | Incomplete; NOT RUN — target implementation/coverage not established. |
| T169 | DB budget below minimum before dispatch marker | Incomplete; NOT RUN — target implementation/coverage not established. |
| T170 | Marker committed then local budget elapsed; positive no HTTP call | Incomplete; NOT RUN — target implementation/coverage not established. |
| T171 | Kill between possible_send commit and actual HTTP, no external invocation | Incomplete; NOT RUN — target implementation/coverage not established. |
| T172 | Operator settle while dispatching or absent result row | Incomplete; NOT RUN — target implementation/coverage not established. |
| T173 | Settlement after persist_outcome clears outbox token | Incomplete; NOT RUN — target implementation/coverage not established. |
| T174 | Trusted noncommit after five reconciliation attempts exhausted | Incomplete; NOT RUN — target implementation/coverage not established. |
| T175 | Stale GET or late worker projection concurrent with settlement | Incomplete; NOT RUN — target implementation/coverage not established. |
| T176 | Exact settlement retry lost reply, different proof/actor and later claim | Incomplete; NOT RUN — target implementation/coverage not established. |
| T177 | Sealed waveform corruption after startup while review/playback requested | Incomplete; NOT RUN — target implementation/coverage not established. |
| T178 | Frozen candidate costly deterministic verification crash vs invalid structural binding | Incomplete; NOT RUN — target implementation/coverage not established. |
| T179 | Low-priority scrub under sustained capture and restart | Incomplete; NOT RUN — target implementation/coverage not established. |
| T180 | Durable blocked marker write fails following confirmed historical contradiction | Incomplete; NOT RUN — target implementation/coverage not established. |
| T181 | Fresh baseline DDL, acquisition reservation device/browser and repeat insert | Incomplete; NOT RUN — target implementation/coverage not established. |
| T182 | Attempt artifact_key change after reservation; wrong derived valid-looking key; same key duplicate | Incomplete; NOT RUN — target implementation/coverage not established. |
| T183 | Large mixed namespace, paged ID and indexed reverse lookups, wrong/extra/missing path | Incomplete; NOT RUN — target implementation/coverage not established. |
| T184 | Clean installation of single baseline with mismatched/nonempty unknown schema/root fixture | Incomplete; NOT RUN — target implementation/coverage not established. |
| T185 | Trace subprocess starts and payload reads over checkpoint run and roll/retire | Incomplete; NOT RUN — target implementation/coverage not established. |
| T186 | Timestamp-preserved same-size active-chunk mutation after intermediate ACK and before boundary; full cold recovery after crash | Incomplete; NOT RUN — target implementation/coverage not established. |
| T187 | Boundary reader close failure, helper hang, and rollover create after failed proof | Incomplete; NOT RUN — target implementation/coverage not established. |
| T188 | Fresh immutable identity.json contains wrong descriptor/config field or missing required key | Incomplete; NOT RUN — target implementation/coverage not established. |
| T189 | Power cut after prepared identity and before source_started, after marker before producer, and after dispatch | Incomplete; NOT RUN — target implementation/coverage not established. |
| T190 | Pinned HTTP/1 request_timeout with DNS/connect/TLS stall and trickle socket reads | Incomplete; NOT RUN — target implementation/coverage not established. |
| T191 | Off-host backup schedule missed/failed, last verified cut age, actual restore drill | Incomplete; NOT RUN — target implementation/coverage not established. |
| T192 | Inventory of direct API call sites, final SQL/asset hashes, detached package imports | Incomplete; NOT RUN — target implementation/coverage not established. |
| T193 | Force DeliveryWorker, reclamation or optional preview child/subtree to exceed its own intensity (no physical custody breach), with active independent capture/socket | Incomplete; NOT RUN — target implementation/coverage not established. |
| T194 | Kill scheduler only with live blocked verification task; kill task supervisor only with live scheduler; clean no-token restart | Incomplete; NOT RUN — target implementation/coverage not established. |
| T195 | Exhaust aggregate RuntimeSupervisor intensity / force parent crash, then attempted child-10 restart; contrast ordinary service shutdown and earlier pool restart | Incomplete; NOT RUN — target implementation/coverage not established. |
| T196 | Fail namespace, nonsealed receipt, source reconstruction and run normalization independently with configured unopened encounters; fail configured opening itself | Incomplete; NOT RUN — target implementation/coverage not established. |
| T197 | Arm then kill at 1s on start 1 and 2; cold restart, repeated restart after normalization, third interrupted and healthy completion on third in separate fixture | Incomplete; NOT RUN — target implementation/coverage not established. |
| T198 | Live worker outlasts its 15s/60s due while scheduler wakes and other IDs are due | Incomplete; NOT RUN — target implementation/coverage not established. |
| T199 | Scale eligible sealed single-fence histories (vary records per chunk at fixed chunks), exact manifest/index and identity binding | Incomplete; NOT RUN — target implementation/coverage not established. |
| T200 | Missing metadata-only/interior/terminal-only chunk, wrong filename, preamble identity/size/previous trailer mismatch, impossible extent, terminal suffix/modified terminal record, symlink | Incomplete; NOT RUN — target implementation/coverage not established. |
| T201 | Imported chain, disconnected retained receipt, no-evidence retained receipt and unanchored/torn predecessor bound | Incomplete; NOT RUN — target implementation/coverage not established. |
| T202 | Corrupt same-size interior record header/metadata/payload or nonboundary trailer while layout anchors remain valid | Incomplete; NOT RUN — target implementation/coverage not established. |
| T203 | Displace raw FD before commit_batch (existing test split), no roll | Incomplete; NOT RUN — Offset precheck and separate regression case added; runtime pending. |
| T204 | Displace FD at before_journal_append after final offset precheck (test hook armed only after identity open), no roll | Incomplete; NOT RUN — Post-check hook regression case added; boundary-only H1 remains incomplete. |
| T205 | Fill ordinary evidence bytes/rows to ceiling while closure reserve available; clinician stop, lost reply, retry | Incomplete; NOT RUN — Operator stop reserve category changed; complete SQL acceptance test absent. |
| T206 | Race block_acquisition after fail_conflict projection with finalizer arm, both lock orders, lost block reply | Incomplete; NOT RUN — target implementation/coverage not established. |
| T207 | Worst-case legitimate closure fact/inventory/receipt bounds and hard total exhausted fixture | Incomplete; NOT RUN — target implementation/coverage not established. |
| T208 | Crash after failed terminal projection during armed run; cold recovery, stale run finish and sealed late conflict | Incomplete; NOT RUN — target implementation/coverage not established. |

## Mix project inventory

These 17 paths were inventoried, not individually compiled or fully reviewed. Candidate project locks are not regenerated.

- `med_ex/core/med_capture/mix.exs`
- `med_ex/core/med_core/mix.exs`
- `med_ex/examples/standalone_owner/mix.exs`
- `med_ex/extensions/med_ex_opus/mix.exs`
- `med_ex/extensions/med_ex_rtc/mix.exs`
- `med_ex/mix.exs`
- `med_ex/tools/maintainer/mix.exs`
- `med_fabric/apps/exam/mix.exs`
- `med_fabric/apps/handheld/mix.exs`
- `med_fabric/apps/preview/mix.exs`
- `med_fabric/core/domain/mix.exs`
- `med_fabric/core/interop/mix.exs`
- `med_fabric/core/store/mix.exs`
- `med_fabric/examples/clinical_core/mix.exs`
- `med_fabric/examples/hex_smoke/mix.exs`
- `med_fabric/mix.exs`
- `med_fabric/tools/maintainer/mix.exs`

## Direct changed source inventory

Tracked edits plus new source/tests, before final ledger/handoff creation. Inspect actual diffs; this is not a complete call-graph proof.

### med_ex
```text
 M CHANGELOG.md
 M IMPLEMENTATION_LEDGER.md
 M README.md
 M VERSION
 M build_support/public_api.exs
 M build_support/release_matrix.json
 M core/med_capture/lib/med_ex/storage/file.ex
 M core/med_capture/lib/med_ex/storage/journal.ex
 M core/med_capture/lib/med_ex/storage/objects.ex
 M core/med_capture/test/storage_v4_test.exs
 M core/med_core/lib/med_ex/canonical_json.ex
 M core/med_core/lib/med_ex/receipt.ex
 M core/med_core/lib/med_ex/serialization.ex
 M core/med_core/test/canonical_json_test.exs
 M core/med_core/test/current_format_golden_test.exs
 M core/med_core/test/revision3_contract_test.exs
 M core/med_core/test/semantic_vectors_test.exs
 M examples/standalone_owner/README.md
 M examples/standalone_owner/mix.exs
 M guides/architecture_and_roadmap.md
 M guides/current_format.md
 M guides/releasing.md
 M guides/technical_contract.md
?? core/med_capture/test/immutable_install_test.exs
```

### med_fabric
```text
 M CHANGELOG.md
 M IMPLEMENTATION_LEDGER.md
 M README.md
 M VERSION
 M apps/exam/CHANGELOG.md
 M apps/exam/README.md
 M apps/exam/VERSION
 M apps/exam/guides/architecture.md
 M apps/exam/guides/getting_started.md
 M apps/exam/guides/handheld_integration.md
 M apps/exam/integration/preview_isolation_test.exs
 M apps/exam/integration/support/measure_manifest_body.exs
 M apps/exam/lib/mf_exam/acquisition_manifest.ex
 M apps/exam/lib/mf_exam/acquisition_recovery.ex
 M apps/exam/lib/mf_exam/exam_application.ex
 M apps/exam/lib/mf_exam_web/acquisition_socket.ex
 M apps/exam/mix.exs
 M apps/handheld/CHANGELOG.md
 M apps/handheld/README.md
 M apps/handheld/VERSION
 M apps/handheld/guides/getting_started.md
 M apps/handheld/lib/mf_handheld/spool.ex
 M apps/handheld/lib/mf_handheld/spool/plan.ex
 M apps/handheld/mix.exs
 M apps/handheld/test/plx_test.exs
 M apps/preview/CHANGELOG.md
 M apps/preview/README.md
 M apps/preview/VERSION
 M apps/preview/guides/getting_started.md
 M apps/preview/lib/mf_preview/capability.ex
 M apps/preview/mix.exs
 M build_support/release_matrix.json
 M config/sources.exs
 M config/sources_test.exs
 M core/domain/CHANGELOG.md
 M core/domain/README.md
 M core/domain/VERSION
 M core/domain/lib/mf_domain/review.ex
 M core/domain/mix.exs
 M core/interop/CHANGELOG.md
 M core/interop/README.md
 M core/interop/VERSION
 M core/interop/mix.exs
 M core/store/CHANGELOG.md
 M core/store/README.md
 M core/store/VERSION
 M core/store/lib/mf_store/acquisition_sessions/settlement.ex
 M core/store/lib/mf_store/device_commands.ex
 M core/store/lib/mf_store/recovery.ex
 M core/store/mix.exs
 M examples/clinical_core/README.md
 M examples/hex_smoke/README.md
 M examples/hex_smoke/mix.exs
 M guides/acquisition_spec_v0_4.md
 M guides/architecture_and_roadmap.md
 M guides/preview_isolation.md
 M guides/releasing_exam.md
?? build_support/reliability_static_audit.py
?? core/domain/test/review_counter_test.exs
?? guides/reliability_implementation_status.md
?? guides/reliability_specification/
```

## Executed static audit

Run `python3 build_support/reliability_static_audit.py --sdk /absolute/med_ex` from Fabric; optionally add `--messages DIRECTORY`. It intentionally returns nonzero for unresolved obsolete interfaces. The Python/JSON/shell/JS checks are syntax checks only; direct symbol scans are conservative and incomplete.

```text
PASS: med_ex/VERSION — 0.7.0
PASS: med_ex/extensions/med_ex_opus/VERSION — 0.4.0
PASS: med_ex/extensions/med_ex_rtc/VERSION — 0.3.2
PASS: med_fabric/VERSION — 0.6.0
PASS: med_fabric/apps/exam/VERSION — 0.6.0
PASS: med_fabric/apps/handheld/VERSION — 0.6.0
PASS: med_fabric/apps/preview/VERSION — 0.6.0
PASS: med_fabric/core/domain/VERSION — 0.6.0
PASS: med_fabric/core/store/VERSION — 0.6.0
PASS: med_fabric/core/interop/VERSION — 0.6.0
PASS: med_ex matrix package closure
PASS: med_fabric matrix package closure
PASS: release matrix equality
PASS: apps/exam SDK requirement
PASS: apps/handheld SDK requirement
PASS: apps/preview SDK requirement
PASS: core/domain SDK requirement
PASS: core/store SDK requirement
PASS: Exam asset revision and pins — PASS Exam asset revision and all 3 SHA-256 pins
PASS: SQL baseline file — e06bb2c11cd9d367d22ff0b4bbe21ff959994928ba0f67866548e2d233cff132
BLOCKED: actual installed SQL fingerprint — requires PostgreSQL and completed schema
PASS: Mix project inventory — 17
PASS: Python AST — 44 files; 
PASS: JSON parse — 11 files; 
PASS: shell syntax — 39 files; 
PASS: JS syntax — 3 files; 
PASS: MJS syntax — 15 files; 
PASS: legacy CanonicalJSON.decode/1 (simple direct calls) — 0 matching lines
PASS: old install_new definitions — 0 matching lines
PASS: old Objects.link direct calls — 0 matching lines
FAIL: target typed Postgres API not yet substituted — 29 matching lines (lexical candidates, not individually adjudicated): med_fabric/apps/exam/integration/control_capability_test.exs:23, med_fabric/apps/exam/integration/control_capability_test.exs:52, med_fabric/apps/exam/integration/control_capability_test.exs:83, med_fabric/apps/exam/integration/finalization_deadline_test.exs:186, med_fabric/apps/exam/integration/preview_isolation_test.exs:167, med_fabric/apps/exam/lib/mf_exam/preview_gateway.ex:444, med_fabric/core/store/lib/mf_store/acquisition_sessions/authority.ex:53, med_fabric/core/store/lib/mf_store/acquisition_sessions/authority.ex:73, med_fabric/core/store/lib/mf_store/acquisition_sessions/settlement.ex:690, med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:146, med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:355, med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:451
FAIL: target Control retirement — 1 matching lines (lexical candidates, not individually adjudicated): med_fabric/apps/exam/lib/mf_exam/device_root_lock/control.ex:1
FAIL: target control_ids retirement — 6 matching lines (lexical candidates, not individually adjudicated): med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:630, med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:643, med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:655, med_fabric/core/store/lib/mf_store/device_sessions.ex:32, med_fabric/core/store/lib/mf_store/device_sessions.ex:67, med_fabric/core/store/lib/mf_store/encounters.ex:91
FAIL: target control_class retirement — 7 matching lines (lexical candidates, not individually adjudicated): med_fabric/apps/exam/integration/control_capability_test.exs:56, med_fabric/core/store/lib/mf_store/acquisition_sessions/settlement.ex:705, med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:362, med_fabric/core/store/lib/mf_store/device_sessions.ex:89, med_fabric/core/store/lib/mf_store/encounters.ex:108, med_fabric/core/store/lib/mf_store/postgres.ex:15, med_fabric/core/store/test/postgres_admission_test.exs:36
FAIL: target database_busy retirement — 19 matching lines (lexical candidates, not individually adjudicated): med_fabric/apps/exam/lib/mf_exam/acquisition_ingress.ex:583, med_fabric/apps/exam/lib/mf_exam/acquisition_manifest.ex:311, med_fabric/apps/exam/lib/mf_exam_web/acquisition_socket.ex:254, med_fabric/apps/exam/lib/mf_exam_web/acquisition_socket.ex:399, med_fabric/apps/exam/lib/mf_exam_web/acquisition_socket.ex:685, med_fabric/apps/exam/lib/mf_exam_web/device_live.ex:76, med_fabric/core/store/integration/device_admission_test.exs:424, med_fabric/core/store/lib/mf_store/control_retry.ex:23, med_fabric/core/store/lib/mf_store/postgres.ex:31, med_fabric/core/store/test/control_retry_test.exs:6, med_fabric/core/store/test/control_retry_test.exs:7, med_fabric/core/store/test/control_retry_test.exs:8
FAIL: target preview_slot retirement — 4 matching lines (lexical candidates, not individually adjudicated): med_fabric/apps/exam/lib/mf_exam/device_root_lock.ex:407, med_fabric/apps/exam/lib/mf_exam/device_root_lock.ex:415, med_fabric/apps/exam/lib/mf_exam/device_root_lock.ex:910, med_fabric/apps/exam/lib/mf_exam/preview_gateway.ex:442
FAIL: target finish_expiry retirement — 4 matching lines (lexical candidates, not individually adjudicated): med_fabric/apps/exam/lib/mf_exam/acquisition_manifest.ex:58, med_fabric/core/store/integration/device_admission_test.exs:519, med_fabric/core/store/lib/mf_store/acquisition_sessions/settlement.ex:735, med_fabric/core/store/lib/mf_store/acquisition_sessions.ex:82
NOT RUN: full Elixir-aware arity, callback, import, struct and warning checks — no parser or BEAM compiler
NOT RUN: native C compile, fixture regeneration, installed package contents, doc link verification — requires completed source and qualification environment
PASS: med_ex-commit-message.txt — maximum 73 characters
PASS: med_fabric-commit-message.txt — maximum 72 characters
BLOCKED: runtime and release acceptance — remaining source work and unavailable pinned runtime
```
