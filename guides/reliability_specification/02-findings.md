# 02 — Findings register

Paths prefixed `X:` are relative to `med_ex`; `F:` to `med_fabric`. Function names are stable anchors in the archived snapshots; see the source inventory. **D** = demonstrated static defect/path; **R** = conditional risk requiring a fault or deployment condition; **L** = limitation or qualification/operational gap; **K** = retain existing invariant. Severity is engineering priority, not a clinical risk classification. Tests are specified in 09; work packages in 11. Multiple findings in one mechanism are intentionally solved by one direct design.

## R01 — Durable SQL commit is an implicit assumption (P0, D/R)

**Evidence:** F:`core/store/lib/mf_store/postgres.ex`, `start_link/1`, `await_ready/2`, `transaction/3`, `migrate/2`, `identity/1`, `@tables`. Readiness is SELECT 1. Transaction setup only sets lock_timeout. Fingerprint checks schema, not server durability settings or necessarily table persistence. `synchronous_commit=off` permits an acknowledged commit to disappear after crash; fsync disabled changes the crash model; full_page_writes off risks torn pages. Replica/read-only or unlogged deployments cannot provide the intended contract. This is a configuration-admission defect, not evidence an actual deployed database has unsafe settings.

**Change:** 03 specifies explicit commit policy, per-connection/reconnect validation, combine the existing write setup query with assertions, and verify all 20 authority relations are permanent after schema bootstrap. Do not impose unconditional `on` and downgrade remote_apply; all local-safe modes must be evaluated against the selected policy. PostgreSQL administrative config must be change-controlled. Qualification must prove WAL/storage behavior, not just read settings. T01–T04.

**Implementation guard:** Schema fingerprint includes exact permanent relation type/persistence; no catalog branch on each connection. Setup failure occurs before mutation-entry marker. T160–162.

## R02 — SQL permits leak, bypass and permanently cap historical encounters (P0, D)

**Evidence:** F:`core/store/lib/mf_store/postgres.ex` `transaction/3`, `permit/3`; `apps/exam/lib/mf_exam/device_root_lock/control.ex`, `device_root_lock.ex` permit handlers and DOWN; `core/store/lib/mf_store/acquisition_sessions.ex` `encounter_scope/4`, `control_ids/2`; `encounters.ex`, `device_sessions.ex`, `records.ex`, `deliveries.ex`. Permit acquired before checkout, released only on normal return. A surviving caller that raises ConnectionError on ordinary saturated queue:false checkout never sends DOWN. A dead caller leaves poisoned state. Raw pool arguments bypass. `control_ids` takes up to 65 historical IDs; `Control` rejects >64, making legitimate future operations fail after history grows, even if no acquisition is active.

**Failure:** pressure on four connections -> caller rescues error -> root slot/ID overlap never released -> expiry/revoke/review unavailable until restart; unrelated raw reads can consume the same pool. More than 64 historical rows independently blocks encounter scope. Polling a backend PID not captured by pinned API cannot prove rollback.

**Change:** remove Control permits and acquisition-ID preflight from SQL path. Replace with typed ordinary/urgent/effect lanes, PostgreSQL row locks, deterministic hierarchy, 2+2+8 connections (existing total). No root SQL admission bridge. Preserve exact per-effect authorization and physical root token. No raw runtime pool fallback. T05–T11.

## R03 — Transaction errors collapse contention, invariant violations and ambiguity (P0, D)

**Evidence:** F:`postgres.ex` rescue maps all Postgrex.Error to `{:database_busy, error.postgres[:code]}`; `core/store/lib/mf_store/control_retry.ex` retries selected codes; `apps/exam/lib/mf_exam/acquisition_ingress.ex` `effect_cause`, `acquisition_manifest.ex` `reserve_settlement`, and Store callers pattern-match shapes. A lost connection after callback/commit cannot be declared known rollback. Ordinary checkout refusal must not poison physical custody. Fatal constraints and serialization need different policies.

**Change:** explicit outcome taxonomy; positive callback/driver phase evidence, conservative unknown after submission; exact readback by stable identity. Atomic caller changes, no generic retries. Pinned SQLSTATE atom vs string verification. T12–T15.

**Implementation guard:** Transaction setup is classified before application callback; explicit unsafe setting is policy violation, not commit_unknown. T160–162.

## R04 — Maintenance claim can remain forever or be released without effect proof (P0, D)

**Evidence:** F:`apps/exam/lib/mf_exam/device_root_lock.ex` `maintain/1`, `finish_maintenance/3`, maintenance gate; `chunk_reclamation.ex` `run/2`, `unlink_files`; `acquisition_recovery.ex` `startup/1`; `acquisition_expiry.ex`. Only success or selected unaccounted-artifact result releases maintenance. A pre-unlink I/O/DB refusal can occupy it forever. Partial unlink followed by exception is not pre-effect. Startup invokes maintenance and can ignore its failure; expiry is delayed by its filesystem pass.

**Change:** one separate reclamation worker, no maintenance in startup/expiry; claim release only for proof no mutation and no live effect, or complete verified deletion; unresolved admitted deletion halts Exam. Unknown namespace stops destructive work, not blindly retried as safe; cold proof required. T16–T20.

## R05 — Verification custody, dead workers and sticky consumer flag (P0, D)

**Evidence:** F:`device_root_lock.ex` `handle_info(DOWN)`, `consumer_down`, `verification_retired?`; `device_root_lock/ledger.ex`; `acquisition_finalizer.ex` `scan`, monitor and deadline handlers; X:`examples/standalone_owner/lib/root_owner.ex`, `core/med_capture/lib/med_ex/storage/root_authority.ex` `check/3`. Dead verification job may remain in root jobs, scheduler cannot retire it, no bounded escalation. Unlinked spawned worker can outlive finalizer. Any non-normal writable consumer DOWN (including shutdown) sets sticky unsafe_consumer; later graceful shutdown halts. Check-only `RootAuthority.check` uses writable request and enlists Store callers (`Recovery`, `Settlement`).

**Change:** scoped physical obligations and explicit completion; independent guardian fail-stops on lost custody or expired retirement grace, including normal exit without completion after admission; read/check-only path not writable consumer; no blanket exemption for :shutdown. Worker supervision and one root slot per job; no polling proof or brutal killing and continuing. T21–T25.

**Implementation guard:** Bounded SDK workers normally exit after reply; current StreamWriter discards close result and Storage.File marks retired before close. Checked physical retirement must precede result; retired unknown is stream-local gate recovery, not global halt. Only unproved physical custody/root loss/post-unlink uncertainty warrants domain halt. T145–150.

## R06 — Resource reservations leak after safe refusal and timer retirement (P0, D)

**Evidence:** F:`acquisition_ingress.ex` `open_reserved`, `open_writer`, `handle_call({:open,...})`, `handle_info({:checkpoint_due,...})`, `retire_writer`, `terminate`; `device_root_lock.ex` `reserve_attempt`, `attempt_quiescent`; Ledger `resources`. Reserve can succeed then pre-effect refusal stop normally without `attempt_quiescent` (per-attempt 512 MiB and 120,000 entries). Timer error ignores retire result and fails to release gate even if clean. A writer may be created before projection fails; not all callers know its PID.

**Change:** one common explicit phase-aware retirement path; release both reservation and gate only after proving no physical admission or confirmed durable prefix/retirement; preserve actual writer identity as soon as created. Failure after successor prep must account for that effect, not infer from reason atom. Retired unknown holds only the affected gate for exact cold proof; unproved physical retirement halts domain. T26–T29.

**Implementation guard:** Do not equate unknown journal result with unretired FD. Hold affected gate for cold proof after checked retirement; release reservation only on exact proof. T145–150.

## R07 — Source admission reservation and cold reconstruction are incomplete (P0, D/R)

**Evidence:** F:`device_root_lock.ex` `admit_source`, `confirm_source`, `abandon_source`, `source_quiescent`, DOWN; `device_root_lock/ledger.ex` `source_eligible?`, `source_quiescent?`; `apps/exam/lib/mf_exam_web/acquisition_socket.ex`; `acquisition_recovery.ex`. Source map may retain unconfirmed dead owner; confirm response is not used as an admission barrier everywhere; SQL admit may have committed on lost reply. Root session map starts empty after cold restart while SQL may contain capturing sessions. Root checks resources, not all opening/gate states when releasing source.

**Change:** single source reservation state tied to SQL admitted identity/generation and physical obligations; on ambiguous SQL admission do not abandon on guess. Rebuild from durable state before endpoint; same source reconnect allowed only exact binding; multiple inconsistent active sources fail closed. Explicit source retirement after all gates, openings, writers and resources proven quiescent. T30–T34.

## R08 — Fragmented root lock protocol and duplicated guardians (P1, D)

**Evidence:** F:`device_root_lock.ex` `initialize`; `apps/handheld/lib/mf_handheld/spool.ex` lock startup; X:`examples/standalone_owner/lib/root_owner.ex` `await_lock/3`. Stream ports can split `locked\n`; Exam and Spool assume one message, while Standalone already accumulates prefix. Identical independent ownership primitives have drifted. Identity marker/lock inode setup before/after lock must remain safe under concurrent root initialization.

**Change:** narrow SDK flock/guardian primitive with bounded exact fragmented read, exit-status handling, independent guardian and checked release; each host retains resource and session policy. Verify marker under acquired lock, never replace live lock inode. T35–T38.

## R09 — Expiry churn starves live sessions, wrong per-ID test and split terminal facts (P0, D)

**Evidence:** F:`core/store/lib/mf_store/acquisition_sessions/settlement.ex` `expiring/1` selects capturing and settlement_pending, unauthorized/expired, LIMIT64 without deterministic order; `expire/2` tests ID membership in that global prefix; `finish_expiry/3` and `settlement_pending/2` split interruption facts/clock/PLX freeze. `apps/exam/lib/mf_exam/acquisition_expiry.ex` quiesces separately. Once 64 already-expired pending rows fill the prefix, active captures may not expire; targeted ID can incorrectly return current.

**Change:** deterministic eligible capturing-only scan, row-local locked expiry recheck; atomically record interruption/clock/frozen inventory and transition, then finalizer alone quiesces. Keep stop semantics and prior admitted effect projection. Distinguish unadmitted no-evidence expiry from corruption. T39–T43.

**Additional proven stop defect (P0/D):** `settlement.ex:13–25` calls `S.fact/4` for `operator_stop` with default ordinary mode; `acquisition_sessions.ex:396–432` subtracts closure byte/row reserve from ordinary limits. At the ordinary ceiling this rolls back clinician stop even with closure reserve available. Use `:settlement` on the fact, audit actual maximum closure charges, preserve hard total limit and verify no false success. 05.1; T205,T207.

## R10 — Finalization prefix starvation and terminalization of infrastructure refusal (P0, D)

**Evidence:** F:`acquisition_sessions.ex` `recovery_ids/1` LIMIT64 ordered by created_at; `settlement.ex` `begin_verification`, `verification_resource_refused`, `verification_failed`, `verification_uncertain`, `retry_verification`; `acquisition_finalizer.ex`. Active/unhealthy prefix is repeatedly selected, capacity refusal and deadline may yield integrity_blocked while still pending and no operator retry path. Existing attempt budget consumed by infrastructure before proof.

**Change:** due timestamp/backoff/failure class on acquisition; filter active before limit, deterministic due order, capacity/infrastructure not integrity; exactly one root slot, phase/freeze-checked result, cold recovery of uncertainty. Genuine contradiction blocked with evidence. T44–T49.

**Implementation guard:** Pre-work run marker and due backoff must be persisted before slot/quiesce/freeze, not merely after failure or begin_verification. Interrupted run park after bounded repeats; deterministic budget separate. Since non-null run already excludes live work, initial due/backoff 15s/60s is independent of physical work and retirement timeout; no 390s delay after a short interrupted start. Normalize once after proof; third interrupted start parks, not the third successful work attempt. Prevent per-row crash-loop without bypassing unresolved cold evidence. T139–144,T197–198.

**Constraint and source-call guard:** `settlement.ex:641–653` directly changes phase in `block_acquisition/3`; `acquisition_ingress.ex:379–388` ignores its outcome after projecting failed terminal. With new terminal due/token constraints, unarmed block must clear due/token atomically. Armed run cannot be cleared by a competing caller; exact failed terminal evidence is retained, the run owner or structural cold proof resolves it before promotion/retry. Handle result in ingress. 03/05; T206,T208.

## R11 — Whole-deployment catalog cap permanently bricks startup/maintenance (P0, D)

**Evidence:** F:`core/store/lib/mf_store/recovery.ex` `@maximum_inventory`, `bounded_catalog!`, `artifact_catalog/2`, `inventory/1`; `acquisition_sessions.ex` `rows/3` 2s; `postgres.ex` 2s control tx. Scans row_to_json of 14 tables, includes full manifest bodies (application bound 64 MiB) and frozen inputs (16 MiB), loads entire catalog; four hypothetical max-sized pairs exceed 256 MiB even without overhead. Exact threshold depends on actual encoded history; smaller may time out. `acquisition_recovery.ex` and `chunk_reclamation.ex` consume catalog at startup and during maintenance.

**Change:** remove arbitrary aggregate byte gate and full deployment materialization, page by exact identities and fetch large immutable evidence one at a time; keep per-object bounds, exact namespace and predecessor proof, offline snapshot consistency and retention pins. No weakening full nonsealed, on-use or offline verification; S1 explicitly approves separate historical sealed startup proof and detection latency. T50–T54.

**Implementation guard:** Bounded File.ls with exact two-way namespace reconciliation; `acquisitions.artifact_key` is NOT NULL UNIQUE and immutable, derived from the existing canonical path hash at both acquisition insert paths and independently recomputed during proof. No custom directory enumerator or expression index. Readiness structural sealed scope only with S1; use bounded chunk-level preamble/extent checks plus exact anchored terminal record for eligible single-fence streams, no record-seeking replay mode. `Receipt` lacks chunk offset and index lacks full metadata-only/ancestor inventory; unanchored retained attempts need existing full proof. No claim of whole-chunk SHA or full intermediate record verification. Full nonsealed, offline and dependent exposure proofs retained. T151–154,T163–164,T181–184,T199–202.

## R12 — Restore inventory omits authority and LSN alone is not cut proof (P0, D/R)

**Evidence:** F:`recovery.ex` `@catalog_tables` 14 vs `postgres.ex` `@tables` 20, catalog projections and `reconcile/4`. Inventory omits browser_sessions, browser_creations, device_credentials, device_grants, encounter_exports, and full deployment_identity; projections omit semantic fields in included tables. A valid subset comparison can fail to detect lost revocation, idempotency binding, delivery timing or other authority. Numeric LSN >= cut does not establish same cluster/timeline ancestry. DB rows and native files must agree; existing proof machinery is valuable but comparison incomplete.

**Change:** canonical framed streaming inventory for all authority relations/semantic columns, explicit normalization only for restore lifecycle fields, exact native proofs, trusted backup cluster/timeline and WAL evidence, offline exclusion. No claim an older backup is current. T55–T61.

**Implementation guard:** Physical backup starts after durable blocked marker and readback; WAL target cannot replay later unblocking. Restored current marker invalid. T165–166.

## R13 — Startup fail-closed ordering is sound; installed recovery entry is incomplete (P1, K/L)

**Evidence:** F:`apps/exam/lib/mf_exam/exam_application.ex` `start`, `schema`, `recover`, `background`; `guides/operations_and_telemetry.md`. Root/pools/schema/recovery precede Endpoint; rest_for_one re-executes earlier ignored startup specs. No need for a pre-ready Endpoint or recovery coordinator. Documented non-listening context does not by itself provide a qualified installed CLI, service restart or offline writer exclusion.

**Change:** preserve structural ordering, CLI starts only root and pools plus non-listening recovery, readiness via service status/exit, align cgroup and shutdown. T62–T65.

**Implementation guard:** Root precedes DB pools in rest_for_one, so pool restart retains old root maps; unlinked finalizer may survive. Fence runtime on critical dependency DOWN, zero-scope reset + new epoch + reconstruct before Endpoint last within one_for_one RuntimeSupervisor. Independent background/preview subtree exit must not restart Endpoint; runtime-parent exhaustion is a distinct escalation and same-epoch rebind is forbidden. Explicit one_for_all settlement task/scheduler subtree drains old tasks before stranded-run scan. `schema/0` currently opens configured encounters before `recover/0`; defer that ordinary startup DML until cold proof and interrupted-run normalization succeed (authorized recovery projections are intentionally durable). 04.5; T147,T151–154,T193–196.

## R14 — Handheld identity and admission precede exclusive custody (P0, D)

**Evidence:** F:`apps/handheld/lib/mf_handheld/session.ex` `run`, `load_identity`, `execute`; `spool.ex`, `paired.ex` `sources`, `interrupt_after_restart`; `guides/spool_and_recovery.md`. Identity read and first hello occur before Spool lock; fresh boot may be minted twice; durable identity is later in execute. Frozen path also uses admission and must reuse exact identity. A lost hello response/crash before durable identity means future invocation cannot know the remote admitted boot.

**Change:** acquire one Spool root/guardian first, prepare exact durable identity and descriptor before network hello, distinguish source_started marker and persisted source clock origin from descriptor (Paired.sources depends on boot/seed/config, not origin_us); reuse identity on retry including frozen, never restart producer after durable started witness. T66–T71.

## R15 — Handheld continuation depends on invocation/service and exit semantics (P1, L/R)

**Evidence:** F:`session.ex`, `paired.ex`, `transport.ex`, `device_control.ex`, `guides/deployment.md`. Existing restart/interrupt and durable spool are real; session may fail-stop VM on unknown custody. Reference CLI/service restart documented, not guaranteed. In-memory producers/transport cannot be treated as restarted by GenServer supervision alone. Restarting after a terminal known interruption must not launch another source.

**Change:** exact same idempotent invocation under service manager; explicit terminal completed/interrupted vs transient failure vs permanent blocked status. Keep existing bounded network reconnect within invocation; no second multi-phase in-VM restart controller. Qualified exact session root/config, source evidence and no duplicate producers. T72–T75.

## R16 — Browser capture is intentionally interruptible; lost creation reply needs clear status (P2 L; P1 R for ambiguity)

**Evidence:** F:`apps/exam/priv/static/acquisition.js`, `exam.js`; `mf_exam_web/acquisition_socket.ex`, `browser_stream_socket.ex`, `router.ex`; `acquisition_sessions.ex` `create_browser`; `README.md`, `guides/failure_matrix.md`. Browser boot/page/pending tail volatile; docs disclaim offline continuity; Store has creation request key bound to browser/session/page. Lost reload key cannot imply existing capture absent. No basis to mandate IndexedDB as P0 fix.

**Change:** explicit interruption/tail status, authorized existing reservation/active acquisition lookup on reload, no auto-start replacement. Retry same-page create exact request; never transfer live page authority silently. Product decision D2. T76–T78.

## R17 — Single review per source is enforced; lost reply UX and manual creation need distinct treatment (P1, D/R; K for uniqueness)

**Evidence:** F:`core/store/priv/sql/001_schema_v3.sql` unique `(acquisition_id,manifest_digest)` and `(manual_id,manual_digest)`, immutable review/observation/outbox; `records.ex` `accept_plan`, `verify_source!`, `put_manual`; `apps/exam/lib/mf_exam.ex` pulse creation, `mf_exam_web/exam_live.ex`, `device_live.ex`, `exam.js`. Duplicate reviews/observations for the same source are prevented, not a defect. Review conflict after lost reply can obscure successful commit. New manual ID/time on retry can create a second evidence source; stable ID alone fails if effective_at regenerated.

**Change:** authorized lookup by evidence, compare exact choice/plan, return canonical existing review; different choice conflict. Manual narrow stable client request key, server time set once, exact logical input compare, no generic queue. T79–T83.

**Implementation guard:** Manual global ID derives canonical domain-separated encounter/actor/request key, avoiding cross-scope collision without new column. T167.

## R18 — Device commands lack caller idempotency and unresolved readback interlock is implicit (P1, D)

**Evidence:** F:`core/store/lib/mf_store/device_commands.ex` `request/5` fresh nonce, `poll`, readback budget; `mf_exam_web/device_action.ex`, `device_live.ex`; `apps/handheld/lib/mf_handheld/device_control.ex`. Duplicate HTTP/UI submission can mint a new command. Oldest outcome_unknown row may remain selected after readback budget exhausted, hiding later requests. It is unsafe to simply skip a prior unresolved physical gain epoch.

**Change:** request/6 caller key with unique scope + exact logical input; replay before deriving new watermarks; authorized status; explicit interlock for unresolved earlier effect, bounded readback schedule, trusted reconciliation or durable stop/interruption, no blind reapply/skip. T84–T88.

**Implementation guard:** Acquire snapshot locks before command idempotency lookup; concurrent same key returns canonical command under lock. T168.

## R19 — Immutable installs do not check close before publication (P1, D/R)

**Evidence:** X:`core/med_capture/lib/med_ex/storage/objects.ex` `install/5`; F:`acquisition_manifest.ex` `install_new/6`; `apps/handheld/lib/mf_handheld/spool.ex` `stage!`, `link_record!`; `spool/metadata.ex`, `spool/batch.ex`. Temp writes and sync exist; close ignored or occurs after link. Error on close before durable publication is not checked. Existing staged temp cleanup discards uninstalled temp files; do not infer they were acknowledged.

**Change:** one narrow checked-close immutable install helper in MedCapture, exact existing bytes verification and sync on ambiguous retry, directory sync, explicit phase errors, deterministic temp housekeeping. Mutable metadata retains atomic rename + directory sync separately. T89–T94.

## R20 — External stat/helper lifetime on hot path and allocation scans (P1, D/R)

**Evidence:** X:`core/med_capture/lib/med_ex/storage/file.ex` `ensure_current`, `append_admitted`, `physical_chunk_stamp`; `objects.ex` `change_stamps` invokes System.cmd stat with no deadline. Two external commands per checkpoint, one after fsync; failure after sync results unknown. F:`device_root_lock/filesystem.ex` allocation/entry scans, Handheld `spool.ex` df. X:`storage_v4_test.exs` deliberately tests same-size changes before/after handoff, nanosecond stamps protect against coarse File.Stat seconds. 

**Change:** delete checkpoint GNU stat and per-checkpoint payload rehash; retain native FD/path/root/size/offset and sync checks. Rehash the bounded active chunk against rolling expected hash and acquire precise stamp at roll/retire, with checked close; exact warm/cold proof retained. Under exclusive qualified custody same-size mutation detection moves to boundary/on-use, not immediate append rejection; H1 accepts that latency, not a blanket integrity improvement. No new NIF, no seconds-only handoff stamp. T95–T99,T155–159,T185–187.


## R21 — FHIR lease lacks end-to-end deadline and claim time is stale (P1, D/R)

**Evidence:** F:`core/store/lib/mf_store/deliveries.ex` `claim_delivery`, `before_dispatch` 15s lease, return shape; `core/interop/lib/mf_interop/fhir_client.ex` `request`, `bounded_body`, `reconcile`; `apps/exam/lib/mf_exam/delivery_worker.ex`. Per-chunk receive timeout not a total deadline; connect, headers, POST/body/GET can outlive lease. Claim object does not establish new remaining lease. Lease expiry cannot cancel remote effect.

**Change:** DB-computed remaining time at dispatch, subtract local elapsed, one monotonic cutoff including projection headroom; adapter-specific qualification, bounded task and no unsafe replay. T100–T104.

**Implementation guard:** DB remaining budget guard before possible_send; recognized before_http reason only on positive no-invocation; unavoidable post-marker crash ambiguity remains. T169–171.

## R22 — Unqualified unknown delivery cannot be resolved with existing settled outcome (P1, D)

**Evidence:** F:`deliveries.ex` `confirmation_allowed?`, `reconcile`, `persist_outcome`, `remediate`; `delivery_attempts` immutable. Unknown on unqualified destination rejects matched observation unless noncommitted/matched/settled history qualifies; no writer for settled. Reconciliation eventually next_due_at NULL; remediation can rearm queries but cannot resolve the causal ambiguity. GET match is not automatically proof this attempt occurred or no latent send remains.

**Change:** authorized proof-based settlement stage and explicit unresolved status; no duplicate unqualified POST; require trusted remote audit/causal resolution and pinned exact identity/digest for confirmation. If no proof, remain unresolved and alert, not a promise of forced progress. T105–T110.

**Implementation guard:** Settlement requires completed result and no active dispatch; original claim token NOT NULL; exact idempotence and executions=0 only when entire history allows retry. T172–176.

## R23 — Preview optional admission leaks root slot and quarantine can exhaust sidecar (P1, D/R)

**Evidence:** F:`device_root_lock.ex` preview slot, DOWN; `preview_gateway.ex` `authorize_candidate` uses SQL effect read only, no artifact IO; `apps/preview/lib/mf_preview/feed.ex`, `peer.ex`, `application.ex`; X:`extensions/med_ex_opus/lib/med_ex/opus/provider.ex`, `c_src/opus_encoder.c`, RTC provider. Root preview slot never cleared on dead caller, optional feature disabled indefinitely. Feed retains quarantine on unknown cleanup. Native Opus C already uses parent-death watcher, kill/wait; BEAM close alone still not proof child reaped. In-process RTC resources share OS domain.

**Change:** remove root preview slot; bound optional authorization in gateway without increasing clinical effect pressure. Sidecar whole-domain restart on unproven cleanup with cgroup and actual teardown qualification. No clinical stop merely for preview; no unbounded quarantine machine. T111–T115.

## R24 — Canonical parser total/object bounds and counter domains mismatch (P2, D/R; P1 for accepted input)

**Evidence:** X:`core/med_core/lib/med_ex/canonical_json.ex` `bounded_containers?` arrays only, max 256 MiB and depth; `receipt.ex`, `stream_cursor.ex` uint64. F:`core/domain/lib/mf_domain/review.ex` counter signed max; SQL `valid_durable_receipt` supports uint64; `device_commands.ex` casts receipt durable_sample to bigint. Many nested objects can blow allocation even under byte limit; valid uint64 receipt rejected or cast fails. Need distinguish clinical counters and SQL generation/time bounds.

**Change:** pure per-call byte/depth/container/total-node bounds, count object entries, duplicate/canonical rules retained; align wire/receipt uint64 through decimal strings/numeric, not JS Number; keep independent signed SQL IDs/epoch limits explicit. T116–T120.

## R25 — Example host poisons on any open error and lacks demonstrated successor recovery (P2, D/L)

**Evidence:** X:`examples/standalone_owner/lib/standalone_owner.ex` `open`, `root_owner.ex` `uncertain`; treats even preflight errors as unknown. Example lacks full cold restart/successor flow. Does not alone prove clinical failure.

**Change:** shared primitive only, explicit refusal vs admitted effect and cold recovery example, direct test. T121–T122.

## R26 — Predecessor and terminal reserve are documented finite limits (P2, L/K)

**Evidence:** X:`recording_limits.ex` `terminal_reserve_bytes`, `storage/file.ex` max predecessors 32; `guides/durability_and_guarantees.md`; F:SQL parent_acquisition_id. Existing terminal reserve and linked repeat are valuable, not a missing guarantee of indefinite continuation. Exhaustion cannot be solved by unbounded chain.

**Change:** expose headroom, alert, stop before reserve consumed, qualified linked repeat only with clinical authorization, preserve boundary. T123–T124.

## R27 — Operational visibility and physical service budgets need a verified contract (P1, L/R)

**Evidence:** F:`ENGINEERING_HANDOFF.md`, `guides/operations_and_telemetry.md`, `LogPrivacy`, finalizer/expiry/delivery loops, root memory claims, Handheld deployment. Existing telemetry and logs are useful; stuck claims, oldest due, unknown remote age and destructive-loss limits are not all observable/qualified. Neither OTP shutdown timeout nor cgroup configuration alone proves kernel IO stopped.

**Change:** existing telemetry, low-cardinality health/counters/ages; bounded safe retirement + alert on unrecoverable dependency; no telemetry DB. Service manager owns retry and no overlapping root. T125–T128.

## R28 — Release evidence is open, not proof of failure-free installed operation (P1 release gate, L)

**Evidence:** F:`ENGINEERING_HANDOFF.md`, `ops/qualify_release.sh`; X:`build_support/qualify_ecosystem.sh`, `qualification_receipt.exs`, `guides/power_loss_qualification.md`. Installed/native/browser/TURN/physical ENOSPC/power-loss/1740s soak lanes have open evidence. Existing receipts hash artifacts and mark NOT RUN; retain.

**Change:** extend existing harnesses with fault cases here; source and installed versions and dependencies pinned, receipts verify, clinical acceptance separate. No duplicate QA framework. T129–T132.

## R29 — Destructive media loss and actual peripheral replay are product boundaries (P1 release decision, L)

**Evidence:** X:`guides/durability_and_guarantees.md`, `power_loss_qualification.md`; F:`guides/operations_and_telemetry.md`, Handheld `guides/deployment.md`. Local root and PG crash guarantee not independent media RPO0. Backup/restore usability is currently constrained by R11/R12. Reference peripheral does not certify real hardware.

**Change:** coordinated exact backup and verified restore, sign-offs D1/D5, no speculative replication. T133–T135.

## R30 — Preserve pure functional and clinical evidence boundaries (K)

**Evidence:** X:`core/med_core/lib/med_ex/{receipt,stream_cursor,recording_limits,canonical_json}.ex`; F:`core/domain/lib/mf_domain/{review,device_measurement}.ex`; SQL immutability; `Effects.authorize_effect`, `project_effect`. Existing architecture separates representation from IO and clinical authority; protected ACK and one-review-per-source invariants are intentional.

**Change:** retain, extend pure validation only where needed, keep retry clock and process policy in host/Store. No generic storage abstraction that erases effect semantics. T136–T138.
