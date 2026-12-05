# 09 — Verification and release qualification

All cases below are **specifications, NOT RUN**. Use existing test suites and release harnesses; no parallel QA framework. A passing unit test proves only its isolated contract. Actual installed, physical and external-effect lanes cannot be replaced by mocking `:file.sync` or by killing an Elixir process on an otherwise healthy OS.

## Independent oracle and harness

Each case records candidate commit/package/archive hashes, pinned environment (Elixir/OTP, PG, kernel/filesystem/storage, driver/native/browser versions), random seed, fault cut, exact intended operation and observed durable boundary, independently read evidence, resource ownership and continuation time, and assertions. Use isolated fixture root and disposable database per integration lane. Never use patient data, actual clinical devices in service, production DB or production filesystem for fault injection. Process kill and service halt tests run outside ExUnit BEAM (subprocess/container/VM, real service unit where needed). A test harness that never actually observes expected fault must fail; no sleep-only assertions. Use explicit event barriers/trace hooks to stop just before/after physical sync, link, directory sync, before SQL commit, after server commit/before client reply, before HTTP invocation/after remote receipt, etc. Fault hooks are test-only and must not grant production bypass. Kill process at barrier, independently restart exact installed service, query DB via separate connection, examine journal via cold parser independent of live writer's receipt, inspect actual filesystem and durable history. Compare acknowledged IDs/bytes, receipts, ancestor chain, exact native proof, review/outbox count, command epochs, remote server commit ledger, spool records and producer witness. Assert new work progress after transient fault, not just exit code. Distinguish safe blocked on deterministic contradiction from permanent in-memory leak. Verify logs and telemetry do not expose payload/credentials. For fatal-domain paths require observed exit, cgroup empty/lock held until old owner gone, then fresh recovery and successful next operation; a DOWN message alone is not sufficient. Use deterministic monotonic fake clock only for pure schedule tests, actual clock/network/OS for installed cases. Record actual latency and memory high-water mark vs approved budgets, no invented SLA.

## Acceptance matrix

| ID | Test / fault | Independent pass oracle |
|---|---|---|
| T01 | Unsafe PG startup settings off individually; session role override; replica/read-only | Refusal before clinical endpoint; no write committed |
| T02 | `remote_apply` configured; local durable allowed modes; reconnect every pool conn | No downgrade; unsafe replacements fail checkout/readiness; exact mode observed |
| T03 | Fresh bootstrap then unlogged required relation/fingerprint drift in disposable schema | Empty valid bootstrap works; altered schema blocks; all 20 relations checked |
| T04 | VM power cut after acknowledged SQL commit and before reply, durable policy | Every ACK row persists; lost reply exact readback; no duplicate, no unqualified failover |
| T05 | Saturate ordinary 2 connections, repeatedly queue:false refuse surviving callers | Urgent still checks out; no root permit exists; later ordinary progress |
| T06 | Kill caller after checkout/during tx; backend rolls back or commits | No shadow lock/permit leak; authoritative state determines retry |
| T07 | Encounter with 65 then 1000+ historical acquisitions | close/revoke/review/delivery still eligible; no historical ID cap |
| T08 | Concurrent create/admit vs encounter close at each lock edge | No new admission after close commit; preadmitted projection exact |
| T09 | Concurrent credential/grant revoke vs heartbeat/authorize | No authority resurrection; valid prior effect projects only exact prefix |
| T10 | Held row lock blocks urgent tx; release later, concurrent other encounter | Bounded contention; other due rows progress; retry after release |
| T11 | Runtime raw pool/mutation audit, preview pressure and urgent lane | No implicit raw pool or urgency fallback; pool total bounded; no physical I/O under SQL |
| T12 | Actual pinned driver queue:false pre-checkout ConnectionError | No application DML; not_submitted, no custody poison |
| T13 | Known 55P03/40001/40P01 rollback vs unique/check/trigger/FK errors | Correct distinct taxonomy; only safe retry codes; business conflicts not busy |
| T14 | Drop socket after server receives DML and at commit reply | Unknown unless positive proof; durable identity lookup; no blind retry |
| T15 | Driver exception, owner shutdown and nested call/callback stage | No false rollback; local stage cleared; unexpected exit propagates; caller contracts compile |
| T16 | Maintenance DB/capacity/namespace read refusal before unlink | Positive no-effect release, subsequent capture works or explicit integrity block |
| T17 | Kill after first unlink, before dir sync or rmdir | Domain stops; only abandoned preparation affected; restart verifies namespace |
| T18 | Fault directory sync/rmdir/parent sync after deletion | Unknown no new admission until cold proof, no data loss |
| T19 | Maintenance refuses indefinitely on unknown namespace | No repeated destructive retry; alert; no accidental Endpoint startup maintenance |
| T20 | Slow maintenance while urgent expiry/stop eligible | Separate worker; urgent SQL transition independent; no duplicate quiesce |
| T21 | Verification worker dies before root slot/admission | No permanent job; due retry, unrelated job progresses |
| T22 | Kill admitted verification worker or its scheduler | Explicit proof retained or domain halt; no slot reuse on DOWN alone |
| T23 | Deadline while storage operation in progress | No new effect; bounded retirement grace then domain stop if unknown; no fake corruption |
| T24 | Read-only RootAuthority.check caller dies/normal OTP shutdown | No writable poison; actual admitted writer death remains fatal |
| T25 | Root/guardian/port killed, also normal exit without explicit admitted release | Old domain stops, lock cannot be reused prematurely, cold startup required |
| T26 | Reserve attempt then known pre-effect open refusal (every current reason) | Bytes/entries/gate return to baseline; no live writer; next open works |
| T27 | Successor preparation succeeds then open refusal; fail during prep | Exact prep retained/reconciled, safe release only on actual proof; retired unknown stream-local; unproved retirement halts |
| T28 | Timer checkpoint failure with conclusive retirement vs ambiguous retirement | Known projected/no-effect releases; retired unknown retains stream gate for cold proof; unproved retirement halts; no duplicate release |
| T29 | Writer started, projection reply lost / ingress killed before tracking completion | Root sees actual writer, no false release; exact cold receipt, no ACK before SQL |
| T30 | Source socket dies pre-SQL submission and after SQL admit before confirm | Safe abandon only before submission; committed binding retained/recovered |
| T31 | Root confirm fails/hello reply lost | No success before confirmation; retry same authorized binding only |
| T32 | BEAM cold restart with capturing SQL row; competing different source | Source reservation reconstructed before endpoint; no incompatible source admit |
| T33 | Multiple contradictory active source rows in offline fixture | Readiness fails explicitly, no arbitrary winner |
| T34 | Source quiescent with opening/gate but no resource entry | No source release until all actual obligations retired |
| T35 | Lock token every split point, malformed/overlong, extra bytes, exit before token | Exact bounded parser, no premature ownership, all three hosts use primitive |
| T36 | Concurrent initial marker/lock creation, symlink/wrong deployment/root substitution | Single inode/owner, wrong root rejected; no live lock replacement |
| T37 | Guardian death and port close during startup/shutdown | No second mutable owner before domain stopped; exact exit observed |
| T38 | Unresponsive helper/lock timeout (disposable OS domain) | Bounded refusal or fail-stop, no orphan lock helper accumulating |
| T39 | 64+ expired settlement_pending precede capturing due rows | Only capturing eligible, every live due row eventually expires |
| T40 | Targeted expire ID outside first page, concurrent heartbeat | Row-local locked predicate, correct cause/generation, no false current |
| T41 | Crash at every expiry tx cut incl clock/interruption/PLX inventory | All or none, no duplicate facts, exact inventory; already-admitted projection preserved |
| T42 | Repeated expiry/stop/revoke on pending/sealed; lost commit | One transition and facts, original disposition/cause preserved |
| T43 | Unadmitted reservation expiry with no evidence | Explicit no_evidence, no reviewable fabricated manifest |
| T44 | First 64 finalization IDs busy/active/unhealthy, healthy later | Active excluded before LIMIT; due backoff; healthy progress |
| T45 | Repeated capacity refusal/dependency contention | No verification attempts consumed; no integrity_blocked; durable due survives restart |
| T46 | Actual deterministic integrity contradiction vs repairable frozen failure | Distinct blocked state; only authorized exact digest retry, no overwrite |
| T47 | Crash at begin verification/freeze/install/promote/commit reply | Exact frozen identity, no second incompatible manifest, due recovered |
| T48 | Scheduler/task restart and root job cap, two slots | Exactly one reserve per worker, no double reservation, no brutal kill/reuse |
| T49 | Deadline and result races, stale monitor/ref | No stale result overwrites sealed; retire only with exact proof |
| T50 | Four or more near-limit manifest/frozen pairs and large valid history | Startup/maintenance no 256MiB aggregate brick; bounded RSS and measured RTO |
| T51 | Missing promised file, same-size changed nonsealed bytes, unknown extra root/stream/fence | Cold startup blocks before listener; sealed payload-only mutation handled by T164/T177, full offline proof rejects |
| T52 | Unpromoted manifest matching vs conflicting immutable frozen input, sealed index mismatch | Exact canonical binding before ready; full deterministic candidate proof before promotion or offline restore; never adopt conflicting bytes |
| T53 | Ancestor-only pin, disconnected durable receipt, frozen/promoted attempt | Never reclaimed; safe unpublished candidate only; per-stream scope proved |
| T54 | Keyset/catalog page interrupted, directory listing fails or exceeds cap, concurrent maintenance reservation | No partial pass marked complete, no deletion based on stale candidate proof |
| T55 | All 20 tables inventory exact, mutate each formerly omitted table | Detect any missing/extra/changed row including revocation and creation keys |
| T56 | Change omitted columns (expiry/hash/lease/due/resource etc), normalization policy | Semantic difference rejected; only listed restore lifecycle fields normalized |
| T57 | Same or larger LSN wrong cluster/timeline, older cut vs later trusted inventory | Restore blocked, no accepted missing later facts |
| T58 | Inventory frame/footer truncation, corrupt length/hash, disk full before publication | Never valid partial inventory; bounded reader, exact counts and digest |
| T59 | Backup while active/unknown attempt, live writer, finalizer/dispatching claim | Offline proof rejects until safe quiescence/exclusion; no false backup cut |
| T60 | Native root+PG/WAL exact coordinated restore and independently verify all rows/files | Same authority and acknowledged bytes; actual new work after readiness |
| T61 | Reconcile final SQL marker commit reply lost, root lock/exclusion lost mid-proof | Query marker, reject lost exclusion; no Endpoint until exact complete proof |
| T62 | Invalid root/settings/schema/recovery failure and endpoint port inspection | No listening clinical endpoint; status via service only |
| T63 | Kill earlier pool child; rest_for_one with :ignore schema/recovery specs | Endpoint stopped within RuntimeSupervisor first; both specs re-run before new runtime bind; no pre-ready route |
| T64 | Installed non-listening CLI inventory/block/reconcile, config mismatches | No Phoenix listener/background; exact root/DB identity, safe exit codes |
| T65 | Installed service stop/restart with grace and rate limit; kernel I/O stall fixture where feasible | No overlapping root; timeout alert; deterministic contradiction not endless silent loop |
| T66 | Two concurrent Handheld invocations before identity | One owner, one durable prepared boot; second refuses before hello |
| T67 | Kill before/after prepared file+dirsync and before first hello | No network admission without durable exact identity; safe absent retry |
| T68 | Host admits hello then reply lost/process killed | Same boot/descriptor/config reconnect; no second remote admission identity |
| T69 | Kill after hello/before source witness and after witness/before producer | Only unstarted prepared branch may start; witness means interrupt/no duplicate production |
| T70 | Kill after local record stage/metadata/ACK-before-unlink | Exact local durable prefix retained, no deletion ahead of downstream receipt |
| T71 | Frozen paired/PLX phase with exact/missing/conflicting seal+inventory | No producer/queue activation; exact inventory or explicit failure |
| T72 | OS service restart exact same config with durable started source | Cold continuation of spool/stop/finalize only; source gap/tail explicit |
| T73 | Invalid config/identity vs known completed/interrupted terminal vs transient failure | Exit classification, no restart loop for known terminal/config; transient retry bounded |
| T74 | Offline authority deadline, local spool full/ENOSPC | Stops production, preserves staged records, exact known gap/unknown tail |
| T75 | Host unreachable then recovers, generation/credential changed | No unauthorized replay/producer; exact downstream durable receipt before reclaim |
| T76 | Browser same-page create lost reply, same request key | Existing reservation returned, no new acquisition |
| T77 | Browser reload/crash with unacknowledged buffer or admitted creation | Authorized status, explicit interrupted/unknown unsent tail; no silent new capture |
| T78 | Old page still active/new page tries resume; unauthorized status | No authority transfer or secret disclosure; explicit stop/expiry before new source |
| T79 | Review commit reply lost, reload and same logical choice | Existing one review/observations/outbox, correct actor and status |
| T80 | Different choice or actor after existing review; concurrent review race | No duplicate source review, explicit conflict/authorized existing result |
| T81 | Manual commit reply lost and repeated stable key at new server time | Same immutable ID/effective_at/value; one manual evidence |
| T82 | Same manual key different value; concurrent same key | Exact conflict or canonical identical result; intentional new key only new measurement |
| T83 | Unauthorized manual/review/creation status lookup | No PHI/credential leak, no mutation, no browser persisted payload |
| T84 | Command POST/LiveView reply lost, retry stable request key after generation changed | Same command id/fingerprint/outcome, no extra device action |
| T85 | Same command key differing gain/actor; concurrent request race | Conflict, unique logical command; authorization preserved |
| T86 | Device apply response lost, Handheld restart durable monitor/readback | Exact history and epoch, no blind reapply; known or explicitly unknown |
| T87 | Unknown readback budget exhausted, later command same target | Explicit unresolved interlock/status, no tight loop/unsafe later dispatch |
| T88 | Qualified readback or durable stop after unknown, wrong boot/epoch | Only exact proof releases interlock; wrong proof rejected, no fabricated noncommit |
| T89 | Immutable install write or sync or close error before link | No final publication/ACK; temp semantics safe; next exact retry |
| T90 | Link then dirsync failure, process/VM cut | Unknown not false success; cold exact verification/retry sync; no replacement |
| T91 | EEXIST exact bytes vs wrong bytes/size/type/symlink | Exact verified file+dir sync only, mismatch blocks, no overwrite |
| T92 | Temp cleanup failure after verified published final, crash leftover | Durable final not falsely lost; recognized safe housekeeping only |
| T93 | Spool record and mutable metadata rename ordering, close fault | No ACK before durable stage; metadata before unlink; preserve exact seal |
| T94 | Physical ENOSPC at each write/sync/link/rename/dir sync | No acknowledged loss, explicit refusal/unknown, preserve reserve/terminal proof |
| T95 | Same-size/inode mutation within same second before roll and retirement; existing warm/cold tests | Boundary full hash rejects, no prefix/promoted successor; native identity/size guard still immediate; unchanged same-size damage/warm handoff assertions; separate displaced-FD contract T203–204 |
| T96 | Boundary stat helper hang/partial output/exit malformed; post-sync native identity failure | Pre-effect refusal vs post-sync unknown; no false receipt; helper/domain retired |
| T97 | Kill after fsync before post-sync identity check/receipt update | Cold journal exact projection, no duplicated payload, no premature ACK |
| T98 | du/df/entry scan pressure/hang at root capacity | Bounded before effect, no undercount/overflow, no data deletion |
| T99 | Hot path benchmarks and warm/cold successor at qualified throughput | Actual throughput/RTO and same integrity; optimization only if equivalent |
| T100 | FHIR slow connect, pool wait, headers and trickle chunks | One absolute budget, bounded local teardown, remote outcome conservative |
| T101 | POST then GET near cutoff, response oversize and no chunk callbacks | No new reset budget, no GET after cutoff, exact pinned body cap |
| T102 | DB dispatch response latency and claim lease stale | DB remaining minus elapsed, projection headroom; no send after local cutoff |
| T103 | Lost before_dispatch reply, kill before/after transport invocation | Exact attempt history; no second unsafe send, claim-only vs possible_send |
| T104 | Remote commits after lease/worker death, lost SQL projection | Lease not remote cancellation; exact history read/reconcile; no false noncommit |
| T105 | Unqualified unknown then exact GET match repeatedly | Remains unresolved/matched_but_unproved; no duplicate POST; visible age |
| T106 | Trusted exact remote settled proof | Immutable settlement stage, confirmed only all attempts safe, exact ref |
| T107 | Positive remote noncommit proof vs empty GET/timeout | Only proof permits retry; absence not proof |
| T108 | Wrong destination/attempt/fingerprint, forged proof or multiple matches | Reject, immutable history unchanged, no unsafe send |
| T109 | Concurrent operator/worker and lost settle reply | Exact idempotent history, no incompatible later send, status readback |
| T110 | Qualified conditional destination and restore unknown attempt | Qualification tied to pinned destination; protected dispatch only; no downgrade |
| T111 | Kill optional SQL authorizer/caller and saturate feed slots | No root preview slot leak; optional work bounded, clinical effects/urgent progress |
| T112 | Installed Opus child failure/parent death, forced unknown cleanup | Actual child reaped/cgroup terminated; sidecar restart, no clinical halt |
| T113 | RTC native teardown failure, Feed/Registry restart active peer | No orphan native ownership or capacity reuse before proof; sidecar domain stop |
| T114 | Sidecar absent/restarting and browser/TURN reconnect | Disposable preview recovers/drop behavior, no dependency of capture ACK |
| T115 | Preview repeated saturation and retirement | Finite slots, no growing quarantine, no new clinical root authority |
| T116 | Canonical scanner object keys/array elements/depth/total max+1 | Bounded rejection before decode; valid max document accepted |
| T117 | Escaped strings, punctuation, unicode, empty/malformed/duplicate keys | Exact canonical behavior, no false container counts, deterministic bytes |
| T118 | 2^63-1, 2^63, 2^64-1, 2^64, leading zero/negative | SQL/domain/SDK consistent uint64 where intended, rejects overflow |
| T119 | Device watermarks above signed max through SQL+JSON+JS | Decimal exact, no bigint cast/JS Number precision loss |
| T120 | Independent signed generation/epoch boundary and successor overflow | Explicit refusal before overflow, no widening unrelated field silently |
| T121 | Standalone safe preflight refusal then next open | No poisoned root on known refusal; no clinical dependency |
| T122 | Standalone kill during admitted effect, exact cold successor | Same-root restart proof, no overlapping ownership, example installed lane |
| T123 | Predecessor 32/33 and terminal reserve near limit | Existing limit honored, headroom alert, explicit stop before reserve exhausted |
| T124 | Linked repeat acquisition after authorized interruption | No silent same-source continuation; clinical provenance and original evidence retained |
| T125 | Backlog/unknown/root claim age and resource counters | Low-cardinality observable metrics and actionable alert; no PHI/secret |
| T126 | Persistent deterministic corruption or dependency unavailable | Service explicit blocked/readiness false, bounded restart policy; no silent zombie |
| T127 | Shutdown grace/cgroup proof and uninterruptible fixture if available | No overlapped owner; documented failure boundary and escalation |
| T128 | Log/telemetry privacy and error taxonomy under injected failures | Redacted stable codes only, status and health visible |
| T129 | Every Mix source root, pinned deps and architectural guards | All 17 source lanes pass; no dependency reversal or implicit raw pool |
| T130 | Detached/selected installed SDK and Fabric packages, hashes/asset revisions | Exact package proof, no sibling path leakage, correct runtime dependencies |
| T131 | Real physical ENOSPC, disposable VM hard power cuts at named boundaries | Independent durable bytes/rows and correct continuation on qualified storage |
| T132 | Existing 1740s dual soaks, native/Chromium/TURN and release receipt tamper/NOT RUN | All mandatory lanes actual pass; missing/tampered evidence rejected |
| T133 | Coordinated restore drill on independent storage | Measured verified cut/RTO; no claim site RPO0 without qualified redundancy |
| T134 | Actual peripheral reset/replay and power-loss behavior | Deferred until physical peripherals exist; mandatory before clinical deployment, measured P/L/D, exact gaps/unknown tail, signed device model; synthetic results are software-only |
| T135 | Destructive-loss and browser clinical decision gates | Explicit signed restrictions or separately approved design; no false guarantee |
| T136 | Pure property vectors receipts/cursors/canonical bytes/clinical review | Deterministic input/output, no IO/time/process side effects |
| T137 | Physical authorize/admit/write/project/ACK at each fault cut | Exact receipt prefix and SQL projection, prior admitted effect may finish after cutoff |
| T138 | Immutable SQL facts/events/reviews/observations/attempts and one-review-per-source | Update/delete and second source review rejected; transaction atomicity retained |

| T139 | Kill scheduler after arm commit before worker spawn; lost arm reply | Exact token persisted; no spawn on ambiguity; cold reset backoff; healthy rows run |
| T140 | Kill/OOM deterministic finalizer after slot, quiesce, freeze or promote | Run armed before all work; first/second interrupted normalized due DB now+15s/60s; no worker-budget delay; immutable freeze/promotion retained |
| T141 | Three consecutive interrupted starts of same oldest acquisition with other due rows | Park exact phase, no repeated service crash-loop, healthy rows progress; active profile retained |
| T142 | Capacity and known transient refusal repeated; deterministic failure budget | No deterministic counter on refusal; arm cleared only after proof; count resets on conclusive retry |
| T143 | Stale run completion, due passes while worker still live; operator rearm wrong digest | No overlapping physical work or stale phase change; authorized exact rearm only after retirement |
| T144 | Scheduler or task supervisor death with live temporary task; direct fixture/API invocation | one_for_all drains old tasks before scheduler scan; no unlinked task/adoption or bypass arm; no new work until retirement/reset; actual domain stop if unproved or stranded per 04.5 |
| T145 | Normal bounded recover/confirm_prefix/prepare_successor/reconcile_terminal worker exits | Explicit checked FD/helper retirement before normal result; no whole VM halt on success |
| T146 | ENOSPC/unknown stream after checked close while unrelated capture continues | Only affected stream gate poisoned; exact cold prefix recovery; healthy ACKs continue |
| T147 | Writer close failure, second close, old rollover FD close failure | No masked :ok, no safe release; track every FD; unproved retirement stops domain |
| T148 | Caller alias timeout while actual bounded worker still running | Actual worker scope tracked; no reopen or reclaim; grace then halt if write retirement unproved |
| T149 | Normal DOWN without proof vs abnormal DOWN after accepted retirement | First unsafe, second stale; no blanket normal exemption or blanket abnormal halt |
| T150 | Read-only checks and playback timeout, concurrent reclaim | No writable poison on check; actual read pin held until retirement, no unsafe delete |
| T151 | Crash each pool process in rest_for_one with stale gates/resources/session/handoff | Immediate admission fence; zero-scope reset, exact new epoch/source rebuild, Endpoint last |
| T152 | Pool process death while physical worker still admitted or unlinked fixture alive | No blind map clear; bounded teardown, fail-stop if unproved; no premature listener |
| T153 | Delayed old capability/timer/completion after runtime epoch change | Reject stale token even if root OS lock unchanged; no stale reservation/ACK |
| T154 | Routine individual Postgrex reconnect; dependency process crash during recovery | Reconnect validates policy without needless root reset; actual process restart re-runs structural recovery |
| T155 | Same-size timestamp-preserved mutation before intermediate checkpoint | No hot-path stat or payload rehash; may be latent until boundary; full roll/retire/cold proof detects and rejects; document H1 latency |
| T156 | Pinned crypto incremental hash_final reuse and bounded boundary FD pread | Expected rolling digest exact after repeated comparisons; no offset disturbance or unbounded buffer |
| T157 | Post-sync FD/path identity/size mismatch and rollover close failure | Unknown not ACK; exact cold prefix; actual close proof required |
| T158 | Mutation at roll/retire boundary, old rolled chunk, warm stamp mismatch | Exact hash+precision proof or full cold fallback; never refresh stale stamps blindly |
| T159 | Max chunk, paired/max concurrent capture with boundary-only rehash | Measure actual checkpoint latency, boundary hash cost/detection interval/cutoff/RTO; block release if H1 acceptance fails |
| T160 | DB connection failure during write setup vs after callback entry | Setup not_submitted, explicit unsafe setting policy_violation, post-entry ambiguity conservative |
| T161 | Fresh schema then reconnect and offline changed relpersistence | No bootstrap catalog dependency; exact schema fingerprint rejects unlogged relation before listener |
| T162 | Strong operator commit mode and runtime DDL privileges | No downgrade; unsafe settings refuse; runtime role cannot alter persistence/schema |
| T163 | Large namespace File.ls cap, extra/missing/duplicate names, symlink | Exact two-way proof using stored indexed artifact_key, paged SQL, recomputed hash and bounded qualified RSS; no OS helper |
| T164 | Large sealed history, missing metadata-only/terminal chunk, changed payload same size | Eligible chunk-level proof rejects missing extents/terminal anchor; unanchored ancestry uses full fold; latent interior damage detected by full use/scrub/restore, requested bytes verified before playback; S1 measured |
| T165 | Attempt base backup before durable blocked commit/readback | Procedure refuses start; no valid inventory/cut published |
| T166 | Restore physical backup and replay selected WAL; later unblocking WAL offered | Restored marker already blocked, no listener; later current cut rejected; full exact proof before unblock |
| T167 | Same manual request key across actor/encounter plus exact repeat | Scoped derived IDs distinct; same scope same evidence/time; changed payload conflict |
| T168 | Two concurrent same command keys interleaved before insert | Snapshot lock before lookup, both identical return same command; differing intent conflict, no unique race busy |
| T169 | DB budget below minimum before dispatch marker | Claim-only history, no possible_send, no HTTP; expiry noncommitted |
| T170 | Marker committed then local budget elapsed; positive no HTTP call | Recognized before_http outcome only; no wrong atom; exact token validated |
| T171 | Kill between possible_send commit and actual HTTP, no external invocation | Conservative unknown even though no transport happened; no blind resend |
| T172 | Operator settle while dispatching or absent result row | Rejected; late result/expiry cannot overwrite accepted settlement |
| T173 | Settlement after persist_outcome clears outbox token | Copies original NOT NULL claim token, stage ordering and immutable proof preserved |
| T174 | Trusted noncommit after five reconciliation attempts exhausted | Reset executions=0 and due now only if all history permits dispatch; other unknown prevents POST |
| T175 | Stale GET or late worker projection concurrent with settlement | Compare locked history ordinal/token/status; no stale overwrite or duplicate send |
| T176 | Exact settlement retry lost reply, different proof/actor and later claim | Idempotent authorized result only, conflict on different proof, no reopen confirmed or incompatible send |
| T177 | Sealed waveform corruption after startup while review/playback requested | No unverified requested bytes/new review; scrub detects, fence/block preserve original evidence; S1 latency |
| T178 | Frozen candidate costly deterministic verification crash vs invalid structural binding | No full finalizer execution before ready; exact frozen pin/structural checks; invalid binding blocks; full offline rejects bad candidate |
| T179 | Low-priority scrub under sustained capture and restart | No capture starvation; incomplete pass not complete, max age alert and scheduled offline full proof |
| T180 | Durable blocked marker write fails following confirmed historical contradiction | Fence admissions/sends, prove persistent service inhibition across reboot if SQL block unavailable; exit 78 alone insufficient; no claim block survived without proof |
| T181 | Fresh baseline DDL, acquisition reservation device/browser and repeat insert | NOT NULL UNIQUE lower-hex artifact_key, canonical hash matches all three paths, constraint/index and schema fingerprint exact; no extension or expression index |
| T182 | Attempt artifact_key change after reservation; wrong derived valid-looking key; same key duplicate | Trigger blocks update; unique rejects duplicate; cold catalog/restore independently reject wrong derivation even if directory exists or absent legitimately |
| T183 | Large mixed namespace, paged ID and indexed reverse lookups, wrong/extra/missing path | Exact bidirectional mapping; absence policy per row, no skipped pages, EXPLAIN unique lookup, bounded memory under cap |
| T184 | Clean installation of single baseline with mismatched/nonempty unknown schema/root fixture | Exact SQL hash, permanent tables/fingerprint and asset hashes; no old schema conversion, no erase/reset; refusal before listener |
| T185 | Trace subprocess starts and payload reads over checkpoint run and roll/retire | No GNU stat or full active-chunk rehash per checkpoint; one precise boundary stamp and bounded full current-chunk read; same-size/warm handoff tests preserved; displaced-FD test split as T203–204 |
| T186 | Timestamp-preserved same-size active-chunk mutation after intermediate ACK and before boundary; full cold recovery after crash | Native identity check alone not proof; boundary/cold rejects exact hash; no promoted/verified prefix; preserve prior receipt and report contradiction; no new invented data |
| T187 | Boundary reader close failure, helper hang, and rollover create after failed proof | No successor or warm proof before verified boundary; checked retirement or domain stop; never bless changed bytes; healthy path resource/latency measured |
| T188 | Fresh immutable identity.json contains wrong descriptor/config field or missing required key | Refuse before hello; no fallback layout; stable boot and exact descriptor across same config restart |
| T189 | Power cut after prepared identity and before source_started, after marker before producer, and after dispatch | Same boot/descriptor; origin stored only in source witness; no new producer on ambiguous restart; conservative interruption, exact durable spool prefix |
| T190 | Pinned HTTP/1 request_timeout with DNS/connect/TLS stall and trickle socket reads | Prove cutoff + projection margin and bounded local retirement; before_http vs unknown exact; no overlapping unqualified send |
| T191 | Off-host backup schedule missed/failed, last verified cut age, actual restore drill | Alert on overdue cut; explicit destructive-loss RPO measured from verified cut, restore RTO measured; all 20 authority tables and native bytes match |
| T192 | Inventory of direct API call sites, final SQL/asset hashes, detached package imports | No superseded arities, tuple adapters or old metadata branches; single fresh schema/asset contract; all 17 Mix projects compile and exact installed lanes |
| T193 | Force DeliveryWorker, reclamation or optional preview child/subtree to exceed its own intensity (no physical custody breach), with active independent capture/socket | Actual RuntimeSupervisor one_for_one sibling replacement only within its budget; same Endpoint/socket PID, independent next durable ACK; no root epoch change; absent sidecar at startup does not block clinical readiness |
| T194 | Kill scheduler only with live blocked verification task; kill task supervisor only with live scheduler; clean no-token restart | Observe old task subtree terminated/drained before replacement scheduler scan, temporary tasks not relaunched; actual scope retirement or fail-stop; no false stranded-live reset, no overlap; no-token retired case restarts locally |
| T195 | Exhaust aggregate RuntimeSupervisor intensity / force parent crash, then attempted child-10 restart; contrast ordinary service shutdown and earlier pool restart | Same-epoch rebind rejected before new listener; root fence and actual cold OS restart/alert on exhaustion; planned orderly stop not falsely fatal; new epoch after structural recovery binds once; no dangling old socket/effect |
| T196 | Fail namespace, nonsealed receipt, source reconstruction and run normalization independently with configured unopened encounters; fail configured opening itself | Compare encounters and encounter_exports rows before/after rejected earlier boot: no startup-open mutation; legitimate earlier recovery projections retained; failed opening prevents listener, valid committed openings exact idempotent retry; healthy boot opens only after proof |
| T197 | Arm then kill at 1s on start 1 and 2; cold restart, repeated restart after normalization, third interrupted and healthy completion on third in separate fixture | Persisted DB-clock due 15s/60s from successful normalization, never +390s; no duplicate postponement on later token-free boot; third interruption parks null due/token, healthy third may promote; deterministic attempt count unchanged by interruption |
| T198 | Live worker outlasts its 15s/60s due while scheduler wakes and other IDs are due | Non-null run excludes it before LIMIT; no overlapping token/slot or rearm from timestamp, independent healthy row proceeds; separate work deadline still enforced |
| T199 | Scale eligible sealed single-fence histories (vary records per chunk at fixed chunks), exact manifest/index and identity binding | Journal chunk read/seek/open counts O(chunks), no per-MEC4 scan; required index/manifest reads and segment CPU accounted separately; exact terminal at EOF and canonical manifest/index; no RecoveredPrefix or actual hash claim; whole history including complex fallback meets approved RTO |
| T200 | Missing metadata-only/interior/terminal-only chunk, wrong filename, preamble identity/size/previous trailer mismatch, impossible extent, terminal suffix/modified terminal record, symlink | Reject before listener; segment offset+payload+trailer bounds and final terminal record digest match trusted receipt; no guessed terminal extent or extra suffix accepted; no claim previous declared SHA independently checked |
| T201 | Imported chain, disconnected retained receipt, no-evidence retained receipt and unanchored/torn predecessor bound | Full existing fold for required retained attempts, exact ancestor/pin proof; no weaker layout fallback on contradiction, no skipped ancestor or speculative extra format; measure actual reconnect mix |
| T202 | Corrupt same-size interior record header/metadata/payload or nonboundary trailer while layout anchors remain valid | S1 may not detect during startup; full scrub/review/restore rejects; requested playback bytes separately verified; explicit latency approval and persistent blocking rule, no evidence promotion from layout proof |
| T203 | Displace raw FD before commit_batch (existing test split), no roll | not_committed/chunk_changed; entire file bytes unchanged, prior receipt generation and full cold recovery exact, checked close; no post-write failure mislabel |
| T204 | Displace FD at before_journal_append after final offset precheck (test hook armed only after identity open), no roll | actual wrong write extent observed, unknown/short_write, no new receipt, original prefix bytes retained, cold parser rejects malformed append; actual same-size retirement hash mismatch returns chunk_changed without prefix |
| T205 | Fill ordinary evidence bytes/rows to ceiling while closure reserve available; clinician stop, lost reply, retry | operator_stop charged :settlement, existing lock/authority guard and one inventory/phase transition; reserve counters exact, no duplicate stop fact; urgent progress under ordinary pool pressure |
| T206 | Race block_acquisition after fail_conflict projection with finalizer arm, both lock orders, lost block reply | No active token cleared by other owner; unarmed block atomically clears due/token under CHECK, or settlement_owned keeps exact run and failed terminal evidence; conclusive retired run blocks before freeze/promotion; no ignored error/false ACK |
| T207 | Worst-case legitimate closure fact/inventory/receipt bounds and hard total exhausted fixture | Reserve is sufficient for qualified ordinary-max closure; true over-limit explicitly refuses/escalates without erasing evidence or claiming stop; no ordinary write consumes reserve |
| T208 | Crash after failed terminal projection during armed run; cold recovery, stale run finish and sealed late conflict | Verified failed terminal blocks after zero-scope proof instead of retry/park; terminal schedule fields consistent, immutable manifest never overwritten, authorized prior admitted evidence preserved; exact idempotent retry |

## Test placement and implementation notes

T193–196: real installed Exam nested supervisor/boot restart lanes; T197–198: durable Store scheduling and real crash/restart/clock tests; T199–202: SDK/Exam namespace fixtures and mixed-history RTO/independent full byte oracle; T203–204: storage_v4 raw-FD test split with existing hook; T205–208: Store closure-capacity and Exam ingress/finalization race integration including subprocess cold boot. All require actual observation, not a mocked pass.

T181–184: Store fresh bootstrap/constraints, Exam namespace and independent restore fixtures. T185–187: SDK storage_v4 and installed physical fault/soak lanes. T188–189: Handheld session/spool lock and hard crash subprocess tests. T190: real pinned Req/Finch adapter and independent server fixtures. T191: existing coordinated backup/restore operational drill. T192: all Mix roots and detached package/asset guard. All cases NOT RUN until executed.

T139–144: Store settlement and Exam finalization deadline/service subprocess integration; T145–150: MedCapture adapter/root test and Exam root fail-stop/ENOSPC integration; T151–154: installed Exam real supervisor restart lanes; T155–159: SDK storage_v4 + qualified actual throughput; T160–162: real Postgrex/schema admission; T163–164, T177–180: full namespace/recovery and scrub with independent full-byte oracle; T165–166: coordinated native backup/restore lane; T167–168: Store and real web concurrent idempotency; T169–176: Store delivery/worker integration and pinned HTTP fixture. These extend existing qualification receipts; no separate harness.

Use existing tests as counterevidence, not merely replace their assertions. `med_ex/core/med_capture/test/{storage_v4_test,storage_enospc_test}.exs` retain same-size mutation, prefix, immutable namespace and terminal reserve cases; add checked-close/link/directory fault and helper bounds. `med_ex/core/med_core/test` pure bounds/receipt/counter vectors; `examples/standalone_owner/test` owner subprocess and safe preflight. Native Opus/RTC extension tests plus installed qualification. `med_fabric/core/store/test/postgres_admission_test.exs` replace old permit-specific cases with real lane/checkout/error tests, no weaken lock or durable admission. Store SQL tests for constraint, exact inventory and due scheduler; `apps/exam/integration/{control_capability_test,schema_recovery_test,finalization_deadline_test}.exs` extend >64 history and lock graph, startup gates, independent native proof and actual root halt subprocess. `apps/exam/test/{root_fail_stop_test,background_workers_test}.exs` exercise explicit custody and worker isolation. `apps/handheld/test/{spool_lifecycle_test,spool_ownership_test}.exs` extend prepared identity/frozen branch and actual lock contention. `core/interop/test` pinned Req/Finch adapters plus actual network fixtures in Exam integration. Preview feed/peer tests preserve no unsafe reuse, assert process-domain stop instead of indefinite quarantine. Add browser reload/command/review/manual workflow tests to existing Chromium lanes and controller/LiveView integration. Build exact test-file placement from current test inventory; do not assume a named helper exists until implemented.

Use parameterized fault cuts, not 208 disconnected frameworks. A case ID may cover several cuts; receipt must enumerate subcases and actual oracle. Example independent oracle skeleton:

```elixir
# Pseudocode for integration harness, existing fixtures own process/DB/VM lifecycle.
for cut <- [:after_file_sync, :after_projection_commit_before_reply] do
  fixture = isolated_installed_fixture(cut)
  operation = send_exact_frame(fixture, stable_identity)
  assert observed_fault_barrier?(fixture, cut)
  kill_disposable_service(fixture)
  assert old_cgroup_retired_or_fail_closed(fixture)
  restart_same_deployment(fixture)
  native = independent_cold_prefix(fixture)
  sql = independent_receipt_query(fixture)
  assert exact_prefix?(sql, native)
  assert all_acknowledged_bytes_present?(fixture, native, sql)
  assert retry_same_identity_or_exact_new_work(fixture, operation)
end
```

## Existing release gates

Provision documented Elixir/OTP, PG, native libs, Chromium, TURN, owned ext4 fixture and hardware; run from committed candidate checkouts, not this extracted review directory. Use new absolute evidence dirs. Existing entrypoints (preflight then real run):

```sh
# med_ex checkout
bash build_support/qualify_ecosystem.sh release --all --evidence /owned/evidence/sdk --preflight
bash build_support/qualify_ecosystem.sh release --all --evidence /owned/evidence/sdk
# med_fabric checkout
bash ops/qualify_release.sh --all --evidence /owned/evidence/fabric --preflight
bash ops/qualify_release.sh --all --evidence /owned/evidence/fabric
```

Follow runner `--help` and guides for required `--sdk`, `--sdk-evidence`, `--artifacts`, `--expectations`, selected `--package` and environment options. Exact final SDK candidate proof needed before Fabric installed lanes; no editable sibling path proof. Run `mix test` in each Mix root with documented prerequisites. Extend existing `qualification_receipt.exs` and scripts to bind case IDs, cuts, result, hashes and evidence; do not mark a test PASS merely because a build succeeds. Existing release handoff marks installed/native/Chromium/TURN/physical ENOSPC/power-loss/1740s soaks open; preserve NOT RUN until actual execution. D1/D2 and S1/H1/D4 are explicit owner sign-offs; D5 is a deferred hardware qualification gate (software-only release cannot claim real-device clinical qualification), not a hidden skipped test; T135 records restriction, mandatory browser interruption and physical local durable cases still execute. No safety certification inferred. Software release only after P0/P1 closed or explicitly accepted documented external/product limitations (not waiver of a demonstrated acknowledged-data loss defect), all relevant P2/retention checks, measured RTO, restore drill and independent staff approval.
