# 11 — Project-by-project implementation plan and traceability

All 17 `mix.exs` projects in both snapshots are in scope. Deepest Mix root owns source inventory; root composed projects have separate source/installed proof. Do not create umbrella, extra broker, new database, generic coordination framework or dependency reversal. Work package order is dependency/build order, not partial deployment. Clean initial deployment in 10.

| Repo / Mix root | Work and disposition | Findings / mandatory case groups |
|---|---|---|
| med_ex `/` (`med_ex`) | composed public SDK contract, update guides, dependency/format/package receipts, run full matrix | R08,R19,R20,R24–R30; T35–38,T89–99,T116–138 applicable |
| med_ex `core/med_core` | pure parser limits/counter contract/receipt properties; retain no IO | R24,R26,R30; T116–120,T123,T136–137 |
| med_ex `core/med_capture` | immutable install, scoped root capability, shared flock guardian, bounded precise helpers, retain journal/receipt/predecessor | R05,R08,R19,R20,R25,R26,R30; T21–29,T35–38,T89–99,T121–124,T137 |
| med_ex `extensions/med_ex_opus` | preserve C watcher and package boundary, verify actual OS child teardown and errors; no new durable state | R23,R28; T112,T129–132 |
| med_ex `extensions/med_ex_rtc` | preserve native lifecycle and isolation, actual installed RTC/TURN cleanup proof | R23,R28; T113–115,T129–132 |
| med_ex `examples/standalone_owner` | replace duplicate lock helper and blind poison; safe refusal and exact cold successor example | R05,R08,R25,R26; T24–25,T35–38,T121–124 |
| med_ex `tools/maintainer` | extend existing qualification receipts, package/API/architecture checks, no product dep | R28,R30; T129–132,T136 |
| med_fabric `/` (`med_fabric_workspace`) | composed/detached pinning, release and guides, coherent greenfield release | R01–R30 applicable; T129–135 and all required integration lanes |
| med_fabric `core/domain` | pure Review counter domain and completeness/choice semantics; no retry/time IO | R17,R24,R30; T79–83,T116–120,T136,T138 |
| med_fabric `core/store` | durable connection/session/schema, explicit transaction taxonomy/lanes, lock graph, due/expiry, all-table inventory, review/manual/command identities, immutable FHIR history | R01–R03,R07,R09–R12,R17–R18,R21–R22,R24,R30; T01–15,T30–34,T39–61,T79–88,T100–110,T118–120,T137–138 |
| med_fabric `core/interop` | retain pure pinned mapping; actual deadline across pinned adapter; trusted settlement proof contract | R21–R22,R28,R30; T100–110,T129–132,T136 |
| med_fabric `apps/exam` | root/guardian/ingress explicit claims, remove SQL/preview permits, preserve startup, source reconstruction, due/finalizer/expiry/maintenance, recovery CLI, UI and delivery | R01–R13,R16–R23,R27–R30; T01–65,T76–115,T125–138 applicable |
| med_fabric `apps/handheld` | lock before prepare/hello, one runner, exact spool/frozen/source status, durable metadata/command readback | R08,R14–R15,R18–R20,R26–R29; T35–38,T66–75,T84–99,T123–135 |
| med_fabric `apps/preview` | retain disposal boundary; positive retirement or OS domain stop; bounded optional behavior | R23,R28; T111–115,T129–132 |
| med_fabric `examples/clinical_core` | detached pure domain/transaction fixture, exercise exact review/manual and durable commit without full UI; no new infra | R01,R03,R17,R24,R30; T01–04,T12–15,T79–83,T118,T138 |
| med_fabric `examples/hex_smoke` | detached consumer exact final packages with installed pins, no sibling source fallback | R28,R30; T129–132,T136 |
| med_fabric `tools/maintainer` | maintain source/installed release receipt evidence and architecture checks, no runtime dep | R27,R28,R30; T125–132,T136 |

## Work packages (implement directly in a coherent candidate)

**WP0 — contract and lock graph.** Review 01 and all findings; record D1,D2,D4,S1,H1 sign-offs, actual failure domains, existing lock/SQL API semantics, initial target RTO and maximum retained history; final thresholds from D3 measurements. Record all current DML, lane, lock order, transaction/physical stage, all result callers. Confirm pinned callback/transport semantics using real dependencies, not assumed documentation. Approve schema and identity/format plan before touching evidence. Establish test fixture and independent oracle. No code that weakens known invariant accepted on theoretical performance grounds. Verify actual OTP one_for_one/one_for_all restart and reverse shutdown (including aggregate parent intensity); approve S1 eligible layout/terminal anchor versus full proof selection and mixed history RTO; validate closure reserve maxima and run-aware conflict lock interleavings. T193–208.

**WP1 — narrow SDK primitive and root proof.** 04 shared lock and RootAuthority scoped check, 07 immutable installer, checked close and bounded active-chunk rehash/boundary helpers, pure counter/parser tests, Standalone hygiene. Implement SDK internal contracts before Fabric calls; keep existing receipt bytes/format, hooks, prefix proof. Remove duplicated installer/guardian only where exact semantics match. No checkpoint stat helpers; qualify boundary-only active-chunk rehash and precise stamps, no speculative NIF. Implement narrow sealed layout reader sharing preamble parsing, not a dual-mode full fold; split raw-FD fault test and preserve same-size retirement error. T199–204. Measure actual helper and allocation overhead. Tests T21–25,T35–38,T89–99,T116–124,T136–137,T145–150,T155–159,T185–187; independent real ENOSPC/power-loss later. Review public API dependency and exact package build. No runtime compatibility wrappers.

**WP2 — SQL authority and schema.** Implement 03 final schema and typed pool lanes, connection/reconnect durability, transaction taxonomy and all call sites, remove historical permit mechanism/Control module atomically with lock-graph replacement. Add due fields, counted interrupted backoff and row-local expiry, operator_stop closure reserve and run-aware conflict block with terminal CHECK, stable command/manual id, review lookup and exact delivery attempts. Store inventory streaming format, all 20 relations and semantic comparison, no blob cap. Edit the single baseline SQL in place, add immutable stored artifact_key at both INSERT paths; no conversion or backfill fixture. Fresh schema/seed and all post-install crash/backup fixtures use exact final baseline. Tests T01–15,T39–61,T79–88,T100–110,T118–120,T138–144,T160–168,T169–176,T181–184,T192,T197–198,T205–208. Review all DML and proofs of no SQL locks across IO; real pinned driver fault tests. This work changes Store APIs; update dependent Exam/Handheld/test/example callers in same candidate, no shim.

**WP3 — Exam lifecycle and recovery.** 04 explicit physical obligations and root guardian fail-stop; safe pre-effect release and actual writer tracking; source reservation and startup reconstitution. 05 SQL-only expiry, one Manifest verification slot, scheduler durable pre-work run/backoff/park, independent maintenance with exact pins, keyset catalog, non-listening CLI. Preserve structural `rest_for_one` recovery-before-RuntimeSupervisor with one_for_one runtime siblings, one_for_all settlement task/scheduler drainage, one bind per recovered epoch and encounter opening after proof and :ignore specs; Endpoint last, zero-scope root epoch reset on dependency process restart. Verify loss of root/caller/worker/scheduler and actual cgroup/lock proof, no zombie poison, full nonsealed/offline cold proof and explicitly approved sealed structural readiness S1. Update config and asset/runtime packaging. Tests T16–65,T95–99,T125–128,T137,T139–154,T163–164,T177–184; actual service kill cases. Remove old `finish_expiry`, `settlement_pending` fallback, permit handlers, preview slot, duplicate maintenance invocation, poisoned indefinite states only after exact replacement. No new recovery coordinator or listening health gating. Include eligible chunk-level sealed layout with full fallback for unanchored retained receipts, actual runtime intensity and boot order proof, run-aware conflict outcome handling. T193–202,T205–208.

**WP4 — Handheld, browser and identities.** 06 lock-before-identity and durable prepared source witness, frozen branch no producer, exact same CLI/service cold continuation. Shared immutable install, mutable spool rename/ACK order. Preserve reference source semantics; D5 real peripheral qualification deferred until actual devices exist, mandatory before clinical use. Browser authorized reload status and explicit interruptibility; no IndexedDB. Review lookup canonical existing result, manual timestamp once and stable request, command request key and unresolved interlock. Update REST/LiveView/static JS and asset hash, no client PHI queue. Tests T66–99,T118–120,T123–124,T167–168,T188–189; browser/TURN lanes and physical storage faults mandatory for software; actual peripheral source qualification deferred until available. Review state transitions and identity before external effect, no duplicate clinical rows.

**WP5 — FHIR and Preview.** 08 deadline from DB lease, bounded adapter and exact unknown policy, authorized trusted settlement append; retain conditional protection and one serial worker. 07 remove optional preview root slot, fixed optional authorizer, sidecar domain stop instead of indefinite quarantine, native actual reaping. Tests T100–115,T125–128,T169–176,T190; actual installed/native/remote fixtures. No unqualified replay or new generic broker. Confirm clinical effect/urgent capacity isolated from optional preview.

**WP6 — qualification, ops and direct deployment.** 09/10: all 17 source roots, candidate SDK installed proof then Fabric selected/aggregate detached proof, qualified storage/physical ENOSPC/disposable VM power-loss, coordinated backup restore, dual 1740s soaks and native/Chromium/TURN. Update existing qualification receipts/hashes and source inventories, operational guides/alerts/systemd. Run all applicable T01–T208, explicit D1,D2,D4,S1,H1 sign-offs and measured D3 qualification, no NOT RUN silent skip. Review exact bootstrap SQL, assets, package pins and empty-namespace initial deployment, with complete post-install coordinated restore proof. No compatibility or conversion work. Only then release one coherent candidate. D5 real peripheral qualification remains separate until devices exist; no unqualified clinical deployment. No production code modified by this specification.

## Finding traceability / closure

| Finding | Implementation chapters | Work package(s) | Cases |
|---|---|---|---|
| R01 | 03,10 | WP2,WP6 | T01–04,T160–162 |
| R02 | 03,04 | WP2,WP3 | T05–11 |
| R03 | 03 | WP2 | T12–15,T160–162 |
| R04 | 04,05 | WP3 | T16–20 |
| R05 | 04,07 | WP1,WP3 | T21–25,T145–150 |
| R06 | 04 | WP3 | T26–29,T145–150 |
| R07 | 04,05 | WP2,WP3 | T30–34,T151–154 |
| R08 | 04,07 | WP1,WP3,WP4 | T35–38 |
| R09 | 03,05 | WP2,WP3 | T39–43,T205,T207 |
| R10 | 03,04,05 | WP2,WP3 | T44–49,T139–144,T178,T194,T197–198,T206,T208 |
| R11 | 03,05,07 | WP1,WP2,WP3 | T50–54,T163–164,T177–179,T181–184,T199–202 |
| R12 | 05,10 | WP2,WP3,WP6 | T55–61,T165–166 |
| R13 | 04,10 | WP3,WP6 | T62–65,T151–154,T177–180,T193–196 |
| R14 | 06 | WP4 | T66–71,T188–189 |
| R15 | 06,10 | WP4,WP6 | T72–75 |
| R16 | 01,06 | WP0,WP4 | T76–78 |
| R17 | 03,06 | WP2,WP4 | T79–83,T167 |
| R18 | 03,06 | WP2,WP4 | T84–88,T168 |
| R19 | 07 | WP1,WP4 | T89–94 |
| R20 | 07 | WP1,WP3,WP4 | T95–99,T155–159,T185–187,T203–204 |
| R21 | 03,08 | WP2,WP5 | T100–104,T169–171,T190 |
| R22 | 03,08 | WP2,WP5 | T105–110,T172–176 |
| R23 | 04,07 | WP1,WP3,WP5 | T111–115,T193–195 |
| R24 | 03,06,07 | WP1,WP2,WP4 | T116–120 |
| R25 | 04,07 | WP1 | T121–122 |
| R26 | 01,07,10 | WP1,WP4,WP6 | T123–124 |
| R27 | 04,08,10 | WP3,WP5,WP6 | T125–128,T139–144,T177–180,T193–198 |
| R28 | 09,10 | WP6 | T129–132,T139–180,T193–208 |
| R29 | 01,05,06,10 | WP0,WP4,WP6 | T133–135,T164,T165–166,T177–180,T191 |
| R30 | 01,03–08 | all | T136–138,T192 |

Each closure requires source diff with removed/added modules and reason; state/lock graph and durable effect contract; exact test cuts and actual evidence; independent review; product decision where limitation. Findings are not closed by this design document. Work package lead records deviations from skeletons and why the direct mechanism meets same invariant with less complexity; no silent weakening. Check dependency graph and all 17 Mix projects after pin updates; source compilation is not detached installed proof.
