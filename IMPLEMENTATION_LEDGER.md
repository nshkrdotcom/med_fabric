# med_fabric: implementation and qualification ledger

## Current checkpoint — 00045, 2026-12-02

The current no-runtime review starts at `d2f415f` on `release/0.5.0`.
The initial-authoring record below is retained as history, not current status.
The supplied chronological worklogs `00040`–`00043` report intervening local
qualification. Production now uses `AcquisitionSessions.manifest/6` and
`AcquisitionManifest.promoted/6`, bounded same-FD reads and the Preview/Gateway
atomic ticket-row repairs. Do not reimplement the old deferred `/6` candidate.
Prior A12 reports cover three maximum-manifest variants but omit backend sample
PIDs; PostgreSQL backend resident-memory evidence still needs completion.

This pass isolates independent tests, scopes the existing migration lock to its
schema, preserves unknown FHIR transport outcomes and validates root budgets
before lock transfer. It removes the dead finalizer wake table and forwarding
scaffolding, fixes ticket-bound DeviceControl release, and repairs Handheld root
and queue crash ownership with one independent lock custodian per spool root.
Root metadata effects use that existing owner. The complete `00045` handoff
records the final ownership, metadata-bound and diagnostic changes in detail.
Browser monitoring now fences asynchronous connection lifetimes and bounds
polling; Talkback fences stale peer and signaling callbacks. The `exam.js`
asset hash is refreshed while acquisition and worklet bytes remain unchanged.
No SQL/schema, wire/MEJ1, golden fixture, SVG, version or lock bytes are changed.

This revised source has **NOT RUN** Elixir formatting, compilation, ExUnit,
Credo, Dialyzer, PostgreSQL/HAPI, browser/native or physical-disk qualification.
Prior runtime passes remain evidence only for their original commits. After
local quality gates, commit reviewed source and refresh the selected SDK proof,
then qualify `mf_handheld` and `mf_exam` archives with their genuine locks.
Original Opus 0.4.0 signed provenance and approved prebuilt SRTP expectations
remain **BLOCKED / NOT RUN**. Full Preview/all-six release and long soak gates
cannot be substituted with source-only or private-SRTP results.

## Historical initial-authoring record

All dates, source dispositions and execution counts below refer to that earlier
authoring snapshot. Consult the current checkpoint and supplied chronological
handoff before using them as a present-day work queue or qualification result.

Authoring date: 2026-12-02. Pinned parent: `5e58c0a2a568a39ec9876dda03d13ce7bba5fc00`.
Authoritative input: revised docset README and `04_implementation_docset/` (revision5).
The docset is not replaced by this implementation status record.

## Qualification limits and decisions

Source authoring is complete for the independent changes recorded below.
Runtime qualification is **BLOCKED / NOT RUN** on the authoring host. No Elixir,
OTP, PostgreSQL, generated Weld artifact, new lock, release archive checksum,
installed consumer result or release receipt was manufactured. No commits,
tags, publication or deployment were performed by the authoring agent. This
ledger records a source diff against the pinned parent; the local reviewer must
record the actual subsequently committed heads and qualification outputs.

The six public package decisions are med_ex 0.6.0, med_ex_opus 0.4.0 unchanged
production behavior, med_ex_rtc 0.3.2, and mf_exam/mf_handheld/mf_preview 0.5.0.
The original Opus archive needs authenticated original release evidence. A
proved native fix may instead justify 0.4.1 with an atomic requirement/matrix
and Preview handling change. Two artifacts remain Weld compositions; four are
direct Mix packages. Domain/Store/Interop and both maintainers remain private.

A12 remains blocked: production Store.manifest/5 and Manifest.promoted/5 are
single retained implementations until PG18/Postgrex proves a safe text limit.
The candidate /6 query exists only in test instrumentation. There is no cap
constant, compatibility wrapper or alternate production path. After the actual
maximum legal-shape/resource proof, atomically implement both /6 replacements
and callers/installed exports, remove the old exports and test substitution,
and requalify playback accounting. The candidate 128 MiB bound is not declared
qualified. All independent read-pool, FD/index bound and deadline changes ship.

Opus busy handling, Feed/Gateway ETS repairs and readiness alternatives remain
evidence-gated. Actual-characterization harnesses are authored; no speculative
production repair is inferred from a source parse. Mandatory RTC **and Preview**
close changes and explicit-context expiry cleanup are implemented regardless of
the eventual Opus decision. Source instrumentation reports its actual modified
source/BEAM identities at runtime; it is not installed-candidate evidence.

The authoring host was Linux 6.18.64 x86_64/glibc 2.41, Python 3.12.16,
Node 24.22.3, npm 11.19.1, Bash 5.2.37, GCC 14.2.0, Git 2.56.1 and jq 1.7.
Node was not the project pin. erl/elixir/mix, PostgreSQL, Docker, Coturn and
shellcheck were unavailable. Pinned host remains OTP 29.1.2,
Elixir 1.20.5-otp-29 and Node 24.19.0. Distro recipes are authored, not
fresh-image qualification results. Preflight readiness and behavioral proof
are separate. Missing runtime inputs do not turn unrun tests into passes.

## P0–P7 source disposition

| Phase | Actual source change and verification boundary |
|---|---|
| P0 | Exact baseline/refs/later smoke-lock-only commit recorded; all29 docset checksums and original short Node/Python tests passed. Original BEAM/PG/native baseline NOT RUN. |
| P1 | Ingress and Spool.Plan use shared FrameV1.bind/3 with existing per-host error categories/native bounds; Store/Handheld use RecordingPlan and SignalFormat. Actual descriptor-hash trace and fence tests authored; raw fingerprint/receipt/cursor semantics retained. |
| P2 | Both duplicate EffectiveUID modules deleted after source-policy comparison/caller migration. Exam/Store use SDK RootAuthority, including second restore proof inside locked deployment transaction. Distinct local root/guardian policies retained. |
| P3 | Postgres.admission explicit acquire/release pair replaces root_owner protocol. Actual transaction caller, sorted IDs, normal return versus uncertain exit and opaque nil token handled. Context effects/read lane is explicit and distinct; all five UI/channel/membership paths migrated. Real saturated-pool/caller traces authored. |
| P4 | Callback-scoped with_segment/9, two root reservations, exact owner/token/DOWN shutdown release, bounded same-FD manifest and16MiB index verification. Single absolute finalizer deadline reaches locked first-write admission; retained reconciliation waits for phase truth+workerDOWN+root retirement. Latest unused33-row settlement fence can be reused only after physical absence/quiescence proof. A12 SQL cap remains gated; real maximum-native-budget/PG/slow-reader measurement harnesses authored. |
| P5 | Mandatory Preview8s close/9s child shutdown and Gateway11s HTTP close include encoder/RTC/Feed proof; repeat cleaned/unknown states skip repeated cleanup. Feed.media_quiescent takes remaining timeout. No Opus known-refusal production branch without native evidence. |
| P6 | Explicit-context expiry owner cleanup and stale registration matching implemented. Actual Feed/Peer/Gateway deterministic kill/transfer/late-publisher/same-claims/churn and readiness restart barriers authored. Conditional ETS/topology repairs intentionally not inferred without execution. |
| P7 | Literal0.6 base requirements and0.3.2RTC, six-package matrix/independent selection, own maintainers/Weld, strict artifact/provenance and actual SDK source-proof consumption, real lock sync/build, installed exports/bytes, host/native/relay/privateSRTP/service-cache setup, asset revision0.5 with unchangedJS, physicalENOSPC and source/installed browser/native/soak lanes. Old launcher removed without wrapper. |

## Breaking API, deletion and caller audit

| Old contract/file | Current replacement and proof boundary |
|---|---|
| Exam.EffectiveUID and Handheld.EffectiveUID files | Deleted; both apps call MedEx.Storage.EffectiveUID.resolve/0. Host-specific refusal tests retained; exact removed-module checks run on installed packages. |
| Postgres.root_owner and Store control_permit/control_returned messages | Explicit admission={acquire/2,release/1}; no Store reference to private Exam protocol. Existing root-owner fields in context/proofs remain legitimate. |
| DeviceRootLock.control/4 | acquire_control/3 and return_control/2; no proxy process; actual caller/unknown cleanup tests. |
| AcquisitionWorkflow.segment/8 | with_segment/9 owns read admission through synchronous verified callback handoff; HTTP busy503 no-store. |
| AcquisitionWorkflow.unregister/1 | Explicit root-owner cleanup through expiry/context; no implicit default root. |
| AcquisitionManifest.run/2 and verify_inputs/2,3 | run/3 and verify_inputs/4 carry the original absolute job deadline. |
| AcquisitionSessions.begin_verification/2 and promote/3 | /3 and /4 check under locks before new durable charge/first mutation. |
| reserve_settlement_attempt/3 | Deliberately retained at arity3; no fence-taking /4. Latest unused durable fence is re-read and reused before cap. |
| Feed.media_quiescent/2 | /3 receives the original close budget's remaining time. |
| Version-specific release executable | Deleted; ops/qualify_release.sh supports exact selected scope or all six. No active wrapper/reference retained. |
| Store.manifest/5 and Manifest.promoted/5 | Not yet retired: single retained production APIs pending A12; test-only /6 candidate exists. Atomic final change/caller/export removal is required after measurements. |

All available source searches were run against real existing paths. Store core
has zero Exam module/private permit/raw root-ownership client references. Root
messages remain only in the SDK client, host servers and test doubles. No
unbounded File.read/send_file remains in the three reviewed playback/recovery
paths. Compile/quoted-AST/prepared/installed audits remain local runtime gates.

## Actual available checks

| Command / scope | Actual exit / result |
|---|---|
| bash ../med_ex/build_support/qualify_projects.sh fabric --fast --checks-only | exit 0; 191 tests across 10 independent commands; no skipped required short command |
| node --test ops/docs_hook_test.mjs | exit 0; 1 tests passed (native/service fixtures only where explicitly documented) |
| node --test apps/exam/test/browser_acquisition_test.mjs apps/exam/test/browser_acquisition_recovery_test.mjs | exit 0; 116 tests passed (native/service fixtures only where explicitly documented) |
| python3 ops/qc_native_test.py | exit 0; 17 tests passed (native/service fixtures only where explicitly documented) |
| python3 ops/verify_soak_report_test.py | exit 0; 9 tests passed (native/service fixtures only where explicitly documented) |
| python3 build_support/host_inputs_test.py | exit 0; 22 tests passed (native/service fixtures only where explicitly documented) |
| python3 build_support/stage_srtp_payload_test.py | exit 0; 4 tests passed (native/service fixtures only where explicitly documented) |
| python3 ops/local_services_test.py | exit 0; 5 tests passed (native/service fixtures only where explicitly documented) |
| python3 ops/qualify_release_test.py | exit 0; 7 tests passed (native/service fixtures only where explicitly documented) |
| python3 apps/exam/integration/support/slow_playback_measurement_test.py | exit 0; 6 tests passed (native/service fixtures only where explicitly documented) |
| python3 apps/exam/integration/support/prepare_playback_fixture_test.py | exit 0; 4 tests passed (native/service fixtures only where explicitly documented) |
| python3 ops/verify_asset_hashes.py | exit 0; asset revision0.5.0 and all3 existing JS SHA-256 pins passed |
| git diff --check | exit 0 in both repositories |
| Pinned-byte and shared-helper comparison using Git blob bytes + SHA-256 | 26 SDK +25 Fabric preserved baseline paths; all original locks/SVGs checked;13 shared pairs byte-identical |
| All six host_inputs.py preflight --repo REPO --package NAME --evidence NEW_DIR | each exit2/unmet_prerequisites; qualification_receipt=false; no successful runtime/mount/native release proof |
| Changed-document relative Markdown link audit | 21 SDK and31 Fabric links initially checked; zero missing targets; new measurement guide links separately verified |
| Both A12 Python component suites and CLI --help, after final capture-progress instrumentation | exit 0; slow driver6 + bootstrap4 tests; both CLI help commands passed. Real HTTP driver/OpenSSL components, mocked PostgreSQL bootstrap boundary; no Fabric runtime proof. |
| Complete source inventory / six-package version and metadata declaration audit | PASS; 226 SDK and354 Fabric files including ledgers,200/313 pinned baseline tracked files, only3 specified Fabric deletions; no forbidden cache/secret filenames, no source symlinks. Actual Hex/Weld payload build remains NOT RUN. |
| Every source file: tree-sitter Elixir / bash -n / Python compile / node --check | {'elixir': 218, 'shell': 21, 'python': 13, 'javascript': 14, 'json': 6}; 0 syntax errors. Not BEAM compile/formatter/runtime proof. |

The original SDK short aggregate passed 4+2+7+3+18+13 tests; the original Fabric
short aggregate passed docs-hook1, browser116, native orchestration14 and soak
verifier7. All six actual selected host preflights returned2 with unmet inputs
and no qualification receipt. Independent C/OpenSSL/system-decoder probes ran;
actual system libopus1.5.2 decoded fixed `f8fffe` to960 samples. These do not prove
native encoder, RTC, browser media or physical cleanup. Tests with fake external
tools explicitly test orchestration, never claim real host readiness.

Real dependency source review included supplied ExWebRTC0.18.0/ExRTP0.4.1;
locked Bundlex1.5.9/ex_libsrtp0.7.5/Membrane provider0.2.4 and pinned
Phoenix1.8.17/LiveView1.2.15 and Plug1.20.4/Bandit1.15.0/ThousandIsland1.6.0
sources were also inspected. RTC stats is a local sender-order fence, not remote
delivery. Pinned HTTP response handoff review is in Fabric integration support;
HTTP/1 synchronous send and HTTP/2 queue completion do not prove remote receipt. Both native SRTP routes remain local
runtime gates with independently frozen actual payload proof.

## Source size and mutable-resource audit

Text-line counts below include comments and blank lines. Tests include textual
fixtures/support; binary files are excluded. Build/qualification scripts are
separate from production source. This ledger is excluded to avoid a recursive
size report. Added/deleted are actual line differences, including new files.

| Category | Parent lines | Revised lines | Added | Deleted | Net |
|---|---:|---:|---:|---:|---:|
| build and qualification | 10153 | 12612 | 2989 | 530 | +2459 |
| documentation | 3775 | 3754 | 795 | 816 | -21 |
| examples | 123 | 123 | 5 | 5 | +0 |
| metadata and assets | 1659 | 1663 | 21 | 17 | +4 |
| production source | 20608 | 20611 | 796 | 793 | +3 |
| tests and fixtures | 15560 | 21087 | 5572 | 45 | +5527 |

The following are **lexical declaration/call-site counts** in production
`core|apps|extensions` lib/C sources, not measured live high-water counts.
Runtime process/mailbox/ETS/FD/Port/memory maxima remain required local evidence.

| Declaration / call | Parent | Revised |
|---|---:|---:|
| module declarations | 80 | 78 |
| GenServer/Supervisor/Task/Agent start_link call sites | 19 | 19 |
| spawn/spawn_link/spawn_monitor call sites | 3 | 3 |
| ETS creation call sites | 6 | 6 |
| Port.open call sites | 4 | 2 |
| atomics.new call sites | 1 | 1 |

SDK adds three modules (pure SignalFormat, pure RecordingPlan and synchronous
RootAuthority client), no application or production process. RTC adds one
per-handle atomic completion cell for physical close proof. Fabric removes two
UID modules and their duplicate native Port.open sites; equivalent execution
uses the existing shared SDK implementation, so this is not a measured reduction
of live child count. Playback adds a bounded two-entry reservation map/monitors
inside the existing root owner, and finalization adds deadline/reconciliation
fields inside existing owners. No new production process, ETS table, database
table, Port provider or runtime dependency edge is introduced. Private
qualification helpers may create explicitly owned test services/children.
No lock or dependency version outside declared requirements is guessed.

## Preserved bytes

Every path below was compared against the exact pinned parent, including unchanged locks.

| Path | Actual unchanged SHA-256 |
|---|---|
| `apps/exam/assets/exam.svg` | `7255cc6b301c87a3401228a1740f36bcbb9d540170af04530ea72b25cd8b759a` |
| `apps/exam/mix.lock` | `91c91bffb6c2e80c3334d58e040d08f1f69a823485175cd0f96892348dbd12f2` |
| `apps/exam/priv/static/acquisition.js` | `cf51b5f0e81758eed8e62d7b89df6a7f8d28a7c53df4a7629545a76e01299fd6` |
| `apps/exam/priv/static/acquisition_worklet.js` | `60490d56a062445d66606f9f6a4839c4b853833ed021e62d482bf86378c46f4b` |
| `apps/exam/priv/static/exam.js` | `5e6f2a773166041b2347dc7b77fce8ae415e7872bf9f1860d7f7287670ba9f4d` |
| `apps/exam/test/fixtures/acquisition_v3.json` | `60b00152ba00219109947a0b80e8b7a584fb26c948425e2ad0fe9242e54cbeef` |
| `apps/exam/test/fixtures/acquisition_vectors_v3.json` | `261cd30d8746a949f12dd858495bc728ff8156ee216704e8e94d384613513bae` |
| `apps/exam/test/fixtures/acquisition_vectors_v3.sha256` | `98e968bd0309bc630b9e75d638bf1f06f173c2335f2709011a1a40f65160466e` |
| `apps/exam/test/fixtures/receipt_vectors_v3.json` | `36abb605ece072b8ad59e47c119975abb0c8bd17921605e707aac74e7d1adae7` |
| `apps/handheld/assets/handheld.svg` | `460e6deb424274722409a3fe32ec786897b908efab18a011be8e2fb31960b169` |
| `apps/handheld/mix.lock` | `a8276c7b575b0eb29d4a1b79f952679f62f69c365d537f8c20f8acdc203d07bf` |
| `apps/handheld/test/fixtures/rdp1_waveform.bin` | `9c12c9fce1db9726760c8b996b6ed45860660ab4214d088a6aaee1551d1d21fb` |
| `apps/preview/assets/preview.svg` | `6b1c8b9e4513533e2de2b99d4b46dfc375fbab69cad7a177b0d01359417523df` |
| `apps/preview/mix.lock` | `296837c00e4be6f0e76c1f4f591c8690471af07a14020ca74123af88370b2ff4` |
| `assets/med_fabric.svg` | `a5e6b8524c22c095fa2b83f5d150b3e8f3ea6ce1aee10a9719f6601036720c81` |
| `core/domain/assets/domain.svg` | `02d6a125fbe4f696e01ab2284bed53c721724e66959c81d2cecc91152cd90413` |
| `core/domain/mix.lock` | `678782474dd53e24da130101265af58621115c870462268d48910e8baa9d4a1c` |
| `core/interop/assets/interop.svg` | `e5f9fef5529372190c2183e61701c34da2e814fdc9ae61efc4752173ce142461` |
| `core/interop/mix.lock` | `0840d525fb1fd8a1b1c4d71580a981a25f183edb5b40d99780c6744c75495775` |
| `core/store/assets/store.svg` | `487d3b711ca75d341e8b73140058ebe3bb1c70894d00f4287d7585e6c47e4e27` |
| `core/store/mix.lock` | `ff7eec091ce3a8380488207b264f04da1f86c64f7511d354c8c99de7af256e70` |
| `core/store/priv/sql/001_schema_v3.sql` | `e06bb2c11cd9d367d22ff0b4bbe21ff959994928ba0f67866548e2d233cff132` |
| `examples/hex_smoke/mix.lock` | `fbd50a0920561878f46e722ef6555d8544abcefb935fa2d9d14dde303827af93` |
| `mix.lock` | `06852c56fa6a22383f149e29adf96419ae181b4c055f1b25ac559e19c08fb535` |
| `tools/maintainer/mix.lock` | `65d48142fa5285aed526391f14fc2d79001d8b326437178071671d29deb9028f` |

These hashes identify baseline source assets/locks, not newly generated release
artifacts. New release lock/archive/Weld identities remain pending actual builds.
Current guides explain exact host/provenance/selected/installed entry points.
All A01–A24 runtime gates remain BLOCKED/NOT RUN; static subchecks above are
not a claim that an acceptance gate requiring runtime behavior has passed.

## Exhaustive path disposition

Pinned tracked paths: 313. Revised files including this ledger: 354. Dispositions: deleted 3, modified 107, new 44, unchanged 203.
Baseline mode is Git mode; revised mode records executable/symlink semantics.
No Git metadata, dependency/build cache, credentials or scratch outputs are part
of the deliverable source tree. Unchanged paths are retained, including dotfiles.

| Path | Disposition | Parent mode → revised mode | Reason |
|---|---|---|---|
| `.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `.gitignore` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `.tool-versions` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `AGENTS.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `ENGINEERING_HANDOFF.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `IMPLEMENTATION_LEDGER.md` | NEW | `-` → `100644` | P0–P7: actual source disposition, checks and blocked qualification record. |
| `LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `apps/exam/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/exam/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/exam/VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `apps/exam/assets/exam.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/config/config.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/config/runtime.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/config/test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/guides/architecture.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/exam/guides/browser_to_record.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/guides/getting_started.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/exam/guides/handheld_integration.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/exam/integration/background_isolation_test.exs` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/control_capability_test.exs` | NEW | `-` → `100644` | P3: explicit transaction admission/read lane and actual caller/pool proof. |
| `apps/exam/integration/device_review_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/device_root_lock_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/encounter_scope_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/explicit_root_expiry_test.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/finalization_deadline_test.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/frame_binding_test.exs` | NEW | `-` → `100644` | P1: pure format/planning/binding contract and parity/regression coverage. |
| `apps/exam/integration/ingress_bounds_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/manifest_enospc_test.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/manifest_read_fault_test.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/outbox_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/playback_budget_test.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/preview_isolation_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/read_lane_consumers_test.exs` | NEW | `-` → `100644` | P3: explicit transaction admission/read lane and actual caller/pool proof. |
| `apps/exam/integration/recording_test.exs` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/schema_recovery_test.exs` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/settlement_reservation_test.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/device_root_owner.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/support/fixtures.exs` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/manifest_body_candidate.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/max_manifest_fixture.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/measure_manifest_body.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/measurement_fixture.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/integration/support/playback_handoff_review.md` | NEW | `-` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/exam/integration/support/prepare_playback_fixture.py` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/prepare_playback_fixture_test.py` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/slow_playback_measurement.py` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/slow_playback_measurement_test.py` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/integration/support/source_barrier.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/acquisition_expiry.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/acquisition_finalizer.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/acquisition_ingress.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/acquisition_manifest.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/acquisition_recovery.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/acquisition_reviews.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam/acquisition_wire.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam/acquisition_workflow.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/clock_observations.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam/context.ex` | MODIFIED | `100644` → `100644` | P3: explicit transaction admission/read lane and actual caller/pool proof. |
| `apps/exam/lib/mf_exam/delivery_worker.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam/device_root_lock.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/effective_uid.ex` | DELETED | `100644` → `-` | P2: migrated all callers to strict SDK EffectiveUID; host refusal tests retained. |
| `apps/exam/lib/mf_exam/exam_application.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam/ice.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam/log_privacy.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam/persisted_frame.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam/preview_gateway.ex` | MODIFIED | `100644` → `100644` | P5/P6: mandatory bounded close and evidence-gated media fault coverage. |
| `apps/exam/lib/mf_exam_web/acquisition_socket.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/browser_stream_socket.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/device_action.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/device_live.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam_web/device_segment.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam_web/device_socket.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/endpoint.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/error_html.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/exam_live.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam_web/layout.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/proxy_identity.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/lib/mf_exam_web/router.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam_web/talkback_channel.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/lib/mf_exam_web/user_socket.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `apps/exam/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/priv/static/acquisition.js` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/priv/static/acquisition_worklet.js` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/priv/static/exam.js` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/acquisition_socket_receipt_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/acquisition_wire_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/background_workers_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/browser_acquisition_recovery_test.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/browser_acquisition_test.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/characterization/preview_gateway_faults.exs` | NEW | `-` → `100644` | P5/P6: explicit real-dependency/owner race characterization, not production hooks. |
| `apps/exam/test/characterization/readiness_restart.exs` | NEW | `-` → `100644` | P5/P6: explicit real-dependency/owner race characterization, not production hooks. |
| `apps/exam/test/clock_observations_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/context_test.exs` | NEW | `-` → `100644` | P3: explicit transaction admission/read lane and actual caller/pool proof. |
| `apps/exam/test/effective_uid_test.exs` | MODIFIED | `100644` → `100644` | P2: strict shared identity/root capability and caller/host tests. |
| `apps/exam/test/endpoint_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/fixtures/acquisition_v3.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/fixtures/acquisition_vectors_v3.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/fixtures/acquisition_vectors_v3.sha256` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/fixtures/receipt_vectors_v3.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/gap_correlation_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/installed_resources_test.exs` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/test/log_privacy_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/persisted_frame_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/playback_admission_test.exs` | NEW | `-` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/test/preview_signal_transport_test.exs` | MODIFIED | `100644` → `100644` | P5/P6: mandatory bounded close and evidence-gated media fault coverage. |
| `apps/exam/test/proxy_identity_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/receipt_vectors_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/exam/test/root_ownership_test.exs` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/exam/test/test_helper.exs` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `apps/handheld/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/handheld/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/handheld/VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `apps/handheld/assets/handheld.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/guides/deployment.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/guides/getting_started.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/handheld/guides/spool_and_recovery.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/integration/local_monitor_fault.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/integration/network_denials.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/device_control.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/diagnostics.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/effective_uid.ex` | DELETED | `100644` → `-` | P2: migrated all callers to strict SDK EffectiveUID; host refusal tests retained. |
| `apps/handheld/lib/mf_handheld/monitor.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/paired.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/plx_adapter.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/plx_peripheral.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/rdp1.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/reference_peripheral.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/session.ex` | MODIFIED | `100644` → `100644` | P1/P2/P4: binding/planner/identity callers; durable spool and physical fault proof. |
| `apps/handheld/lib/mf_handheld/spool.ex` | MODIFIED | `100644` → `100644` | P1/P2/P4: binding/planner/identity callers; durable spool and physical fault proof. |
| `apps/handheld/lib/mf_handheld/spool/batch.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/spool/plan.ex` | MODIFIED | `100644` → `100644` | P1/P2/P4: binding/planner/identity callers; durable spool and physical fault proof. |
| `apps/handheld/lib/mf_handheld/transport.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/lib/mf_handheld/wire.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `apps/handheld/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/effective_uid_test.exs` | MODIFIED | `100644` → `100644` | P2: strict shared identity/root capability and caller/host tests. |
| `apps/handheld/test/fixtures/rdp1_waveform.bin` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/monitor_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/plx_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/receipt_vectors_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/session_cleanup_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/source_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/spool_enospc_test.exs` | NEW | `-` → `100644` | P1/P2/P4: binding/planner/identity callers; durable spool and physical fault proof. |
| `apps/handheld/test/spool_event_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/spool_receipt_test.exs` | MODIFIED | `100644` → `100644` | P1/P2/P4: binding/planner/identity callers; durable spool and physical fault proof. |
| `apps/handheld/test/startup_privacy_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/handheld/test/test_helper.exs` | MODIFIED | `100644` → `100644` | P1/P2/P4: binding/planner/identity callers; durable spool and physical fault proof. |
| `apps/handheld/test/wire_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/preview/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/preview/VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `apps/preview/assets/preview.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/config/config.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/config/runtime.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/guides/getting_started.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/preview/guides/isolation_model.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `apps/preview/lib/mf_preview/application.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/lib/mf_preview/capability.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/lib/mf_preview/endpoint.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/lib/mf_preview/feed.ex` | MODIFIED | `100644` → `100644` | P5/P6: mandatory bounded close and evidence-gated media fault coverage. |
| `apps/preview/lib/mf_preview/log_privacy.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/lib/mf_preview/peer.ex` | MODIFIED | `100644` → `100644` | P5/P6: mandatory bounded close and evidence-gated media fault coverage. |
| `apps/preview/lib/mf_preview/timeline.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `apps/preview/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/test/capability_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/test/characterization/feed_faults.exs` | NEW | `-` → `100644` | P5/P6: explicit real-dependency/owner race characterization, not production hooks. |
| `apps/preview/test/characterization/peer_faults.exs` | NEW | `-` → `100644` | P5/P6: explicit real-dependency/owner race characterization, not production hooks. |
| `apps/preview/test/feed_test.exs` | MODIFIED | `100644` → `100644` | P5/P6: mandatory bounded close and evidence-gated media fault coverage. |
| `apps/preview/test/log_privacy_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/test/peer_test.exs` | MODIFIED | `100644` → `100644` | P5/P6: mandatory bounded close and evidence-gated media fault coverage. |
| `apps/preview/test/support/source_barrier.exs` | NEW | `-` → `100644` | P5/P6: mandatory bounded close and evidence-gated media fault coverage. |
| `apps/preview/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `apps/preview/test/timeline_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `assets/med_fabric.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/archive_registry.exs` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/check_srtp_source.sh` | NEW | `-` → `100755` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/docs_hook.html` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/host_inputs.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/host_inputs_test.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/opus-SHA256SUMS` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/prepare_qualification.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/prepare_srtp_input.sh` | NEW | `-` → `100755` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/project_qc.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/receipt_fixture.sh` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/release_matrix.json` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/run_project_qc.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `build_support/seed_srtp.exs` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/stage_srtp_payload.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/stage_srtp_payload_test.py` | NEW | `-` → `100644` | P5/P7: owned selected host/native input preparation, verification and physical proof. |
| `build_support/weld.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/workspace.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `build_support/workspace_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `config/runtime_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `config/sources.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `config/sources_test.exs` | MODIFIED | `100644` → `100644` | P1–P7: traced caller/contract migration and retained regression behavior. |
| `core/domain/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `core/domain/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `core/domain/VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `core/domain/assets/domain.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/lib/mf_domain.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/lib/mf_domain/device_measurement.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/lib/mf_domain/evidence.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/lib/mf_domain/native_value.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/lib/mf_domain/review.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `core/domain/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/test/device_measurement_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/test/mf_domain_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/test/support/measurement_fixture.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/domain/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `core/interop/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `core/interop/VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `core/interop/assets/interop.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/integration/device_fhir_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/integration/hapi_integration_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/integration/support/native_fhir.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/lib/mf_interop.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/lib/mf_interop/fhir_client.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/lib/mf_interop/json.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/lib/mf_interop/observation.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `core/interop/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/test/device_observation_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/test/observation_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/interop/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/.formatter.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/CHANGELOG.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `core/store/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `core/store/VERSION` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `core/store/assets/store.svg` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/integration/device_admission_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/integration/encounter_exports_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/integration/postgres_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/integration/support/fixture.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/acquisition_sessions.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `core/store/lib/mf_store/deliveries.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/device_commands.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/device_sessions.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/encounters.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/json.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/measurement_events.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/postgres.ex` | MODIFIED | `100644` → `100644` | P3: explicit transaction admission/read lane and actual caller/pool proof. |
| `core/store/lib/mf_store/records.ex` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/lib/mf_store/recovery.ex` | MODIFIED | `100644` → `100644` | P2–P4/P6: root/read lifetime, bounded bytes, deadlines, reconciliation and fault proof. |
| `core/store/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `core/store/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/priv/sql/001_schema_v3.sql` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/test/deliveries_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/test/json_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `core/store/test/postgres_admission_test.exs` | NEW | `-` → `100644` | P3: explicit transaction admission/read lane and actual caller/pool proof. |
| `core/store/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/README.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/clinical_core/README.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `examples/clinical_core/mix.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/clinical_core/test/independent_host_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/clinical_core/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/hex_smoke/LICENSE` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/hex_smoke/README.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/hex_smoke/config/config.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/hex_smoke/mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `examples/hex_smoke/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/hex_smoke/test/published_packages_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `examples/hex_smoke/test/test_helper.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/acquisition_spec_v0_4.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/architecture_and_roadmap.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/browser_to_record.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/clinical_core.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/failure_matrix.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/handheld_demo.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/media_verification.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/operations_and_telemetry.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `guides/preview_isolation.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/releasing_exam.md` | MODIFIED | `100644` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/resource_qualification.md` | NEW | `-` → `100644` | P1–P7: current contracts, breaking replacement, host/qualification status; history retained. |
| `guides/security_and_clinical_boundary.md` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `mix.exs` | MODIFIED | `100644` → `100644` | P7: version/requirement, package or doc composition; six boundaries retained. |
| `mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `onboard.sh` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/browser/check.mjs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/browser/endpoint.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/browser/media.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/browser/microphone.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/browser/preview.mjs` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/check_hardening.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/check_hardening_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/detached_artifacts.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/detached_artifacts_test.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/detached_consumers.sh` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/dev.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/docs_hook_test.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/enroll_device.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/browser_capture.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/fault_build.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/handheld/lab.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/monitor_viewer.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/oracle.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/oracle_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/paired_review.mjs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/process_lab.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/process_lab_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/soak.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/soak_client.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld/soak_test.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/handheld_acceptance.exs` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/handheld_demo.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/installed_contracts.exs` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/lab_fhir.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/local_services.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/local_services_test.py` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/package-lock.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/package.json` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/preview_browser_fixture.exs` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/prove_fabric_sources.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/qc_detached_release.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qc_fabric_sources.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qc_native.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qc_native_test.py` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qc_preflight.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qc_services.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qc_sources.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qualify_core_host.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/qualify_medex_0_5_fabric_0_4.sh` | DELETED | `100755` → `-` | P7: replaced by qualify_release.sh; no shim or current invocation. |
| `ops/qualify_release.sh` | NEW | `-` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qualify_release_stages.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/qualify_release_test.py` | NEW | `-` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/run_exam.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/seed_exam.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/soak.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/source_context.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/source_lane_cache.sh` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/verify_asset_hashes.py` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `ops/verify_browser.sh` | MODIFIED | `100755` → `100755` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/verify_native_report.jq` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/verify_soak_report.jq` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/verify_soak_report_test.py` | MODIFIED | `100644` → `100644` | P7: scoped release, provenance, exact installed/source/service or packaging verification. |
| `ops/with_enospc_fixture.sh` | UNCHANGED | `100755` → `100755` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/mix.exs` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
| `tools/maintainer/mix.lock` | UNCHANGED | `100644` → `100644` | Preserved baseline bytes/mode and existing behavior/corpus. |
