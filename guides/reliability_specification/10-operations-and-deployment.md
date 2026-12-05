# 10 — Installed operation, disaster recovery and clean initial deployment

This is the operational contract for R01–R15, R21–R29. Source of truth: current repository release runner, `med_ex/guides/{durability_and_guarantees,power_loss_qualification}.md`, `med_fabric/guides/{operations_and_telemetry,failure_matrix,architecture_and_roadmap}.md`, `apps/handheld/guides/{deployment,spool_and_recovery}.md`, `ENGINEERING_HANDOFF.md`. Do not execute these illustrative procedures on a real deployment without approved runbooks, verified backups, safe clinical stop and platform ownership. No production credentials or PHI in command arguments/logs.

## 10.1 Services and readiness

**Initial installation only.** There are no live users or production data. Build/install the mutually consistent SDK and Fabric candidate against an empty database and empty owned artifact/spool namespaces. Provision qualified local storage and role separation, initialize exactly the single baseline SQL file and root markers, validate SQL hash/fingerprint, `artifact_key` and all invariants, exact installed assets and dependency pins. Refuse an unexpected nonempty namespace or schema mismatch; never reset an unknown deployment. No schema conversion, prior-version rollback, data backfill, old arities or trigger suspension. Execute approved software qualification and five owner decisions before release; actual device qualification before clinical use. Verify backup/restore from newly created representative acknowledged data, not empty fixtures alone. Day-two operations below apply once evidence exists. Development work packages are build order, not staged deployment.

Use existing deployed release/CLI entrypoints, not a new architecture. Exam starts root ownership, pools, schema, Registry/Writers, then recovery/reset (cold proof, normalize runs, only then open configured encounters); finally one_for_one RuntimeSupervisor binds new epoch and starts bounded background, optional PreviewSupervisor and Endpoint last (04). Separate non-listening recovery CLI invokes exact same Store and AcquisitionRecovery APIs under root ownership but allows `recovery_state=blocked`; no PubSub/Endpoint/workers. It validates deployment config, root identity, DB durability and current schema, obtains exclusive offline writer exclusion, then performs one explicitly named operation. Do not use ordinary runtime `Application.ensure_all_started(:mf_exam)` if it brings Endpoint up. Package a dedicated release command invoking a minimal supervisor (root + typed DB pools + needed registry/physical recovery dependencies), explicit cleanup. No ad hoc operator raw SQL toggles recovery_state. Return nonzero on any unknown proof. Proposed CLI command names are new entrypoints, not claims they exist today:

| Command | Preconditions | Result |
|---|---|---|
| `recovery status` | read-only explicit config, authorized ops | current/blocked, reason and safe age; no listener, no automatic mutation |
| `recovery block` | service stopped/drained or controlled quiescing procedure, root acquired, exact deployment | durable blocked marker/cut preparation, verify commit |
| `recovery inventory --output <owned-path>` | blocked, writer exclusion, safe quiescence, verified root | complete framed manifest with digest and trusted backup binding (05) |
| `recovery reconcile --inventory <trusted-file>` | exact restored DB/WAL/root, blocked, exclusion | exact compare/proof and atomic current marker or stays blocked |
| `recovery verify` | offline same root, no other writer | cold proof report only; no current marker unless reconcile explicitly approved |

Use authenticated operator role and OS file permissions, avoid CLI secrets in process list. Inventory output restricted mode0600 and parent directory ownership, trusted copy stored independently. Bind command to exact deployment UUID/root and expected schema, no `--force` to ignore missing evidence. CLI error codes distinguish retryable infrastructure vs deterministic integrity block vs bad configuration vs success. CLI shutdown proof matters as much as normal runtime; if admitted physical effect unresolved, halt domain, leave blocked, never claim success. Health via service manager and existing telemetry; do not start listening clinical Endpoint prior to recovery. If separate health listener is genuinely needed, use read-only nonclinical minimal service, not a bypass; baseline systemd status/exit sufficient.

### Example systemd policy (adapt actual installed binary and config)

These are proposed unit fragments, **not existing unit names/paths or executed installation**. Set OS account and directories from actual deployment; root and PG credentials restricted, native helpers permitted under reviewed sandbox. Preview has separate account/cgroup and cannot access artifact root; Handheld separate spool root/account. Systemd `Restart=on-failure` and `KillMode=control-group` do not prove I/O completed; check old cgroup and flock, fail closed if stuck. Align `TimeoutStopSec` with child shutdown budget and measured sync latency. `StartLimit` alerts operator, does not silently hide loss of progress. Persisted finalization arm/backoff and bounded interrupted-run parking prevent a single work item consuming the restart limit. Do not shorten due on reboot. Exit 78 prevents automatic restart only for that invocation, not arbitrary later manual/boot startup; S1 requires tested persistent service inhibition if confirmed historical integrity block cannot be durably recorded in SQL. A known terminal Handheld interrupted result only exits 0 after durable stop/handoff per 06; configuration/integrity exit 78 stops auto restart. Use service wrapper mapping exact existing CLI return to explicit statuses, not shell swallowing nonzero. Example initial values subject to qualification:

```ini
[Unit]
Description=MedFabric Exam (qualified deployment)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
User=medfabric
Group=medfabric
UMask=0077
EnvironmentFile=/etc/medfabric/exam.env
ExecStart=/opt/medfabric/exam/bin/mf_exam start
Restart=on-failure
RestartSec=5s
RestartPreventExitStatus=78
KillMode=control-group
TimeoutStopSec=90s
SendSIGKILL=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
```

Actual release bin name and environment keys verified from release config, not these placeholders. `Type=simple` active means process running, not clinical readiness; health/readiness only after recovery and actual endpoint. If implementing sd_notify already supported, notify READY only after structural recovery; no new dependency solely for readiness. Do not expose a pre-ready clinical endpoint. Reverse runtime shutdown is Endpoint-first; verify nested supervisor/worker drainage fits the actual service TimeoutStopSec. Systemd restart budget is aggregate, not a proof that every failure sequence resumes automatically. Preview unit analogous with separate binary/cgroup and no root path; failure not `Requires=` for Exam. Handheld unit exact configured acquisition/spool/identity; no template that substitutes random acquisition each restart. Use `RestartPreventExitStatus` only for known permanent config/integrity/terminal status, not transient database network; service health alert on blocked and restart limit. `TimeoutStopSec=90s` initial policy, child `shutdown` and physical grace 45/30s initially; actual stop can exceed if kernel uninterruptible, never start replacement overlapping. Ensure service manager checks old processes and root lock. Operator checks `systemctl status`, cgroup processes, lock custody, durable DB marker and read-only proof; don't `kill -9` root lock helper while writers remain, don't remove lock file or marker to force restart.

## 10.2 Operator decisions and incident runbook

| Signal | Immediate safe action | Recovery / proof required |
|---|---|---|
| durability setting violation | stop readiness/new writes; alert DB owner | correct change-controlled settings, validate every pool/reconnect and schema, exact restart; inspect acknowledged commit risk |
| ordinary pool saturated | bounded refusal, urgent lane remains isolated | inspect backlog/row locks; no blind connection expansion; release test hold and verify progress |
| root lost / physical retirement unproved | affected domain halt, no further admission | old cgroup retired, flock reacquired, exact cold journal/SQL reconciliation, readiness only on proof |
| stream effect unknown but checked retirement | hold affected stream gate only | exact receipt recovery before reopen; other captures continue |
| repeated interrupted finalizer starts | durable 15s/60s backoff after normalization, park third interrupted start; alert | authorized rearm after exact custody/phase/freeze proof; unrelated due work continues; work deadline is not retry delay |
| runtime child subtree intensity breach | one_for_one restarts child only within parent budget, preserve Endpoint; alert | inspect subtree; do not reset whole root for unrelated optional fault |
| runtime parent intensity breach / repeated unrelated poison rows | fence; reject same-epoch runtime rebind; OS cold restart or rate-limit intervention | no stale listener; verify scopes/epoch, exact blocked/parked rows; multiple poison rows can still exhaust StartLimitBurst |
| historical scrub detects contradiction | fence new admissions and sends, preserve data, controlled drain/stop and durable blocked marker | full offline proof or qualified clinical investigation; no auto-delete |
| stale maintenance/verification age | stop new effect on claim, grace | known pre-effect/retired release; otherwise domain stop; no manual state-map clearing |
| integrity contradiction, unknown file, missing receipt bytes | preserve all data; no cleanup or force start | trusted native backup+DB/WAL proof or explicit clinical investigation, not guessed adoption |
| oldest due settlement exceeds target | inspect failure class, capacity, phase | capacity/backoff safe retry; deterministic integrity block separate; no force promote |
| root/spool headroom low | deny new capture before reserve, finish explicit terminal | verified reclaim only abandoned/unpinned; approved capacity add or linked repeat; never delete retained evidence |
| Handheld source interrupted | preserve spool, exact invocation cold resume | no duplicate producer; report durable prefix, known gap and unknown tail; new linked acquisition only authorized |
| browser reload | explicit interrupted/unknown tail; retrieve status | no automatic new acquisition/authority transfer |
| command outcome unknown | interlock same target, readback only | exact durable proof or explicit stop/qualified reset; no reapply by timeout |
| FHIR unresolved | do not resend unqualified | trusted remote proof or GET-only rearm; preserve attempt history, operator role |
| Preview cleanup unknown | stop/restart Preview only | cgroup retired, optional slots recover; clinical capture remains independent |
| restore mismatch/older cut | blocked, no listener | locate exact later WAL/root/inventory or document unrecoverable loss under clinical incident process; cannot mark current by fiat |

Clinical incident owner records affected acquisition and acknowledgement range in authorized incident system, not application telemetry. Distinguish data loss confirmed, suspected, and unknown produced tail. Do not treat lack of complaint as proof no loss. Evidence retained for root cause and medical-device reporting as applicable; regulatory determination by qualified organization, not this engineering specification.

## 10.3 Observability without another authority

Extend existing Telemetry and `LogPrivacy`; no telemetry database. Stable low-cardinality fields: operation class, lane, phase, bounded reason category, elapsed/age, count, bytes/entries high-water; no device IDs, encounter IDs, paths, commands, credentials, SQL query args, FHIR resource or remote ref in logs. Authorized UI/CLI may show exact identities from Store where clinically necessary; telemetry aggregated. Suggested initial alert defaults, approve/tune measured environment: oldest runnable settlement >2 verification deadlines; repeated capacity refusals >5min; root admitted retirement past configured grace triggers domain halt, not just alarm; unknown delivery age > one existing reconciliation window; headroom below one new capture + terminal reserve refuses new work and alerts. Report queue due/running/blocked counts separately, last successful scan/projection/reconcile, urgent checkout/row-lock latency, root guardian healthy and resource reservation totals, source authority deadline and local spool P/L/D gap aggregate, actual OS service restart count, Preview dropped/latest slots and restart count. Do not confuse `integrity_blocked` with resource pressure. Record blocked recovery reason and elapsed pass/cursor (no PHI); do not advertise percent complete if total unknown. Build dashboards/alerts on existing ops stack; do not make health write clinical data. Test privacy by injecting exceptions containing fake secrets and checking output redaction.

## 10.4 Backup and exact restore drill

D1 selects local crash/power-loss only. Scheduled coordinated off-host backups initially daily or at clinic-session end; record last verified usable cut and age, alert if late or failed. The actual site-loss RPO equals elapsed time since usable cut, and restore RTO must be measured. Before any destructive loss claim, formally accept D1. Local sync/WAL is not a separate failure domain. Backups must cover native root, authoritative database including WAL, trusted complete inventory, deployment/format identity, code/package and operational configuration (secrets stored separately under appropriate controls). Approved backup cadence and storage redundancy determine site-loss RPO. A backup is not qualified until restored and verified. No copy of live journal or independently timed PG dump and filesystem tar presented as exact coordinated cut.

**Create a cut:** stop new clinical acquisition/command/HTTP admission, finish or explicitly interrupt sources and settle admitted effects; preserve unknown external attempts, don't wait for imaginary noncommit. Drain background writers, no active physical readers/deletes/jobs or live dispatching lease, exact quiescence. Stop runtime service, acquire non-listening root and enforce DB writer exclusion, set blocked marker and verify committed. Cold proof both directions. Generate framed exact inventory of all authority tables, take native PG backup with required WAL and actual backup system/timeline metadata and root copy while blocked, sync/verify both, finalize trusted inventory header/footer binding to this cut. Ordering details must use actual backup tooling: an inventory can be created before backup header finalized, but cannot be published as complete until native backup manifest/cut and exact stable semantic state bound; don't write a synthetic WAL LSN as final backup label. Verify hashes and restore prerequisites, protect independent copies. Resume original deployment only through exact proof/current marker and cold startup, not raw SQL unblock. If failure during backup, stay blocked until validated original root/DB unchanged and safe reopen. Retain previous good backup; incomplete new copy never replaces it.

**Restore:** on isolated owned environment, actual native DB/WAL restore to trusted cut and root restore; never mix different cuts. Verify same cluster system identifier, timeline ancestry and backup/WAL identity; a later LSN on unrelated timeline is not evidence. Acquire offline root, validate schema and blocked marker; compare all 20 tables row digests and exact native files, including credentials/grants/browser creation and outbox history. If newer trusted inventory indicates missing facts, do not mark current; recover later WAL/root or escalate acknowledged loss. Missing trusted later inventory cannot prove there were no later ACKs; operational records determine RPO. Final exact proof under exclusion, atomic `current` marker, readback if lost reply, orderly relinquish root, normal startup performs approved readiness verification before Endpoint; full offline proof already completed. Confirm new capture/review/command and qualified delivery (test endpoints only) after restore. Record exact recovered cut, actual data loss/gap if any, RTO, independent oracle and signed acceptance. Never use real external destination in drill. Retain protected originals until approved review. No restore from hashes alone.

**Mandatory backup cut ordering:** physical PostgreSQL base backup starts only after `recovery_state='blocked'` commits under validated durable policy and independent exact readback confirms marker/deployment, with all other writers excluded. Include that commit in backup/WAL target; stop replay before any later current/unblocking commit. Bind inventory/native root to same cut. Restore with service disabled and verify restored marker already blocked before any runtime boot; a current marker is an invalid backup/cut, not permission to fix it after listening. Full offline verification, including historical payload bytes, precedes atomic current transition. Test boot directly from copied backup without manually blocking; it must not listen. S1 routine readiness does not weaken this contract.
