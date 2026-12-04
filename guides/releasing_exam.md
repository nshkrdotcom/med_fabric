# Coordinated release qualification and host setup

This is the full six-package integration manual. Execute commands in the
checkout named in their introduction. For independent SDK work, use the
[MedEx release guide](https://github.com/nshkrdotcom/med_ex/blob/main/guides/releasing.md).
Package versions below are candidate targets, not a statement of publication.

## Package contract

| Package | Version | Build | Direct ecosystem requirements |
|---|---|---|---|
| med_ex | 0.6.0 | Weld: MedCore + MedCapture | None |
| med_ex_opus | 0.4.0, unchanged production behavior | Direct Mix | None |
| med_ex_rtc | 0.3.2 | Direct Mix | None |
| mf_exam | 0.5.0 | Weld: Domain + Store + Interop + Exam | med_ex ~> 0.6.0 |
| mf_handheld | 0.5.0 | Direct Mix | med_ex ~> 0.6.0 |
| mf_preview | 0.5.0 | Direct Mix | med_ex ~> 0.6.0; Opus ~> 0.4.0; RTC ~> 0.3.2 |

There are six public packages, two Weld artifacts and four direct packages.
The private projects and the Fabric coordinator are not published packages.
Physical recording storage is revision 4: `deployment-v4.json`,
`acquisitions-v4`, MEH4 chunk preambles, MEC4 checkpoint groups,
`medex.journal.v4`, StreamIndex schema 4 and
`medfabric.acquisition-manifest.v4`. SDK `api_revision` remains 3. The
`medfabric.acquisition.v3` wire contract, SQL schema, nine-field receipt, MBQ1
Handheld spool, MEX1/MEJ1 wire framing and Weld v2 retain their existing formats.
There is no compatibility alias, old-format reader, automatic reset or migration.
All existing clinical, recording, receipt, recovery and optional media roles remain.

This source snapshot is **not release-qualified**. Elixir/OTP, PostgreSQL 18,
real native encoder/RTC/browser runs, generated Weld artifacts and genuine new
locks must be exercised locally. No new lock, bundle, artifact checksum, release
receipt, tag or publication has been invented. The unchanged Opus version must
use its original lock-verified Hex archive; edits to tests or documentation
do not authorize rebuilding different bytes as version 0.4.0. Only a proved native
fix permits a 0.4.1 version/requirement change and qualification of that pair.

## Choose the operation

The single stage/input declaration is `build_support/release_matrix.json`.
The checked-in `host_inputs.py` copies are identical. Its plan has exact package
closure, source projects and selected input IDs. The SDK's `--all` selects three
SDK packages; Fabric's `--all` selects the complete six-package integration.
Exactly one selector and a new external private evidence directory are required.

SDK commands, from a MedEx checkout (no Fabric checkout required):

```sh
build_support/qualify_ecosystem.sh release --package med_ex --preflight --evidence /private/new-base-preflight
build_support/qualify_ecosystem.sh release --package med_ex_rtc --preflight --evidence /private/new-rtc-preflight
build_support/qualify_ecosystem.sh release --all --preflight --evidence /private/new-sdk-preflight
```

Fabric commands, from a Fabric checkout:

```sh
bash ops/qualify_release.sh --package mf_handheld --preflight --evidence /private/new-handheld-preflight
bash ops/qualify_release.sh --package mf_preview --preflight --evidence /private/new-preview-preflight
bash ops/qualify_release.sh --all --preflight --volume /private/owned-ext4 --evidence /private/new-full-preflight
```

`--turnserver /absolute/turnserver` overrides discovery only for a relay lane.
`--enospc-root /absolute/marked-fixture` uses an already provisioned and verified
fixture. Otherwise the selected ENOSPC stage uses the local owned loop helper.
An irrelevant package does not probe PostgreSQL, Docker, TURN or loop privileges.
Preflight returns 2 on unmet inputs and reports all independent missing inputs
plus blocked dependents in `host-preflight.json`. A zero preflight exit records
readiness only; it never issues qualification success or a release receipt.
Preflight performs owned capability probes and never installs or fetches inputs.

For ordinary source work, activate the pinned toolchain, run `mix setup` and
`mix quality` in the owning checkout. Use `mix setup --locked` and
`mix quality --release` only with genuine current locks. Project-specific work
uses `mix quality --project PATH` and `mix test --project PATH -- TEST_ARGS`.
A disposable Fabric `.mix_sources.json` may point at a new SDK source checkout;
it is the sole development selector. Remove only the selector created by that
invocation. An installed package never contains a selector or source fallback.

## Explicit system prerequisites

The following recipes are **authored, not exercised on fresh distro images in
this environment**. Record the exact OS image, architecture and results locally
before claiming support. They provision build prerequisites, not project runtime
versions. Use an ordinary Linux user with `/proc`, GNU tools and trusted CA roots.
Package-manager privileges follow the operator's normal policy.

```sh
# Debian / Ubuntu prerequisites
sudo apt-get update
sudo apt-get install build-essential pkg-config libssl-dev libevent-dev python3 python3-venv git bash curl jq tar gzip ca-certificates openssl util-linux e2fsprogs coreutils

# Fedora prerequisites
sudo dnf install gcc gcc-c++ make pkgconf-pkg-config openssl-devel libevent-devel python3 git bash curl jq tar gzip ca-certificates openssl util-linux e2fsprogs coreutils

# Arch prerequisites
sudo pacman -S --needed base-devel pkgconf openssl libevent python git bash curl jq tar gzip ca-certificates util-linux e2fsprogs coreutils
```

Install and activate exactly `.tool-versions`: Erlang 29.1.2,
Elixir 1.20.5-otp-29 and Node 24.19.0. For example, with an already installed mise:

```sh
mise install erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0
mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- elixir --version
mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- mix local.hex --force --if-missing
mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- mix local.rebar --force --if-missing
(cd tools/maintainer && mise exec erlang@29.1.2 elixir@1.20.5-otp-29 node@24.19.0 -- mix deps.get --check-locked)
```

Activate those tools in the shell before further commands. Record actual Hex,
Rebar, compiler, linker, OpenSSL, libc, util-linux and filesystem versions.
`flock --no-fork`, `sh`, GNU `du` and `stat` are runtime storage capabilities;
a PATH name alone is insufficient. Pure SDK work requires no PostgreSQL or TURN.
Weld 0.20.3 is locked under each repository's own `tools/maintainer` project.
The separate Weld minimum-toolchain gate remains owned by Weld, not this product.

## Private native inputs and offline preparation

These commands explicitly permit network fetch/build, use no sudo and modify no
system service. Each prints shell-quoted absolute paths/settings; review and
apply the printed settings in the qualification shell.

```sh
python3 build_support/host_inputs.py prepare opus
python3 build_support/host_inputs.py prepare opus-decoder
python3 build_support/host_inputs.py prepare libsrtp
python3 build_support/host_inputs.py prepare srtp-prebuilt
python3 build_support/host_inputs.py prepare coturn
```

| Input | Identity and offline route | Functional qualification |
|---|---|---|
| Opus source | Xiph 1.5.2; vendor `SHA256SUMS`; absolute `MED_EX_OPUS_TARBALL` | Real static encoder build, packet4 oracle, actual shared decoder |
| Decoder | Separate shared library; absolute `MED_EX_OPUS_DECODER` or system lookup | Load, version, known-packet decode and real encoder output |
| libSRTP | 2.7.0 commit ee1a77c9f9dc02c42bda9901038c500c5efe4cfa; `MED_EX_LIBSRTP_TARBALL` | pkg-config compile/link/load and actual RTC native context |
| Coturn | 4.19.2 commit 32d62f3be6180bd9e870e5d5bb4c047075b4627c; `MED_EX_COTURN_TARBALL` | Exact child socket/STUN readiness, graceful stop, actual relay media |

Private source pins are in `host_inputs.py`; Opus's pin is also copied to Fabric
and compared during integration. A bad explicit archive or binary override fails
without network fallback. Builds use an owned XDG cache, archive/type validation,
private staging, a lock and atomic publication. Identity includes source, recipe,
target, compiler/options, linked libraries and output inventory. Cache reuse
rechecks files, modes and links. A new compiler/library invalidates old evidence.
The decoder is a test input, not an added package dependency. Ordinary installed
Opus keeps its existing static encoder build and verified source-fetch behavior.

RTC exercises the default Bundlex prebuilt payload and a separate private
pkg-config build. The locked provider selects the target and URL. The release
tooling verifies the downloaded SRTP archive against the upstream release digest
before staging it in Bundlex's cache.

```sh
build_support/prepare_srtp_input.sh /absolute/selected/project /private/new-native-input.json
build_support/check_srtp_source.sh /absolute/installed/consumer /private/new-source-consumer /private/new-source-native.json
```

The first verifies/seeds Bundlex's actual cache before compiling ex_libsrtp.
The second reuses the actual consumer lock in a fresh project, applying only
`config :bundlex, :disable_precompiled_os_deps, apps: [:ex_libsrtp]`; it records
loaded native objects and creates a real SRTP NIF context. Apply the private
prefix's printed `PKG_CONFIG_PATH` and loader settings first.

The relay uses an explicit private config, foreground child, exact UDP ownership
and a transaction-matched STUN probe (10 s startup, 3 s TERM, 2 s forced cleanup).
Only its own child and paths are retired. Credentials stay out of argv and
reports. Use static credentials for standalone RTC/Preview and a shared REST
secret for Exam-issued browser credentials. Forced cleanup is not a successful
graceful-stop proof. A functional STUN probe is not media qualification.

```sh
# Execute from the selected project, with the correct helper path.
python3 /absolute/repository/build_support/host_inputs.py relay --mode static -- mix test --only turn --include turn
```

## Fabric services, browser and storage

Use one PostgreSQL **18** server bindir with `initdb`, `pg_ctl`, `postgres`,
`createdb` and `psql`. On Debian/Ubuntu enable the official PostgreSQL package
repository for the exact distribution release before explicitly installing
`postgresql-18` and `postgresql-client-18`. Fedora/Arch users must select a
repository/package set that actually supplies major 18; do not accept a newer
system default merely because `psql` is present. Set, for example,
`MED_FABRIC_PG_BINDIR=/usr/lib/postgresql/18/bin` only after verifying that path.
Preflight checks every selected binary's major. `ops/qc_services.sh` uses that
same bindir and owns its disposable cluster. Never target an inherited live DB.

Release FHIR uses a local Unix-socket Docker daemon and this preloaded image:

```sh
docker pull hapiproject/hapi@sha256:4771a178e764896c83881c1b3a52bd487e53d06e1acc3653ea0db0c6f6b2b8a1
```

The local developer alternative keeps `bash onboard.sh --integration`,
`ops/dev.sh` and `ops/local_services.sh`. It needs full Temurin JDK 21.0.9+10
(`mise install java@temurin-21.0.9+10`), both `java` and `javac`, pinned Maven
3.9.11 and the pinned HAPI 7.6.0 starter. Initial Maven dependency resolution
requires network access or a prepared trusted local Maven repository. Source,
Maven archive, recipe, Java/Javac and WAR identities are recorded and checked;
a marker file or existing WAR alone is insufficient. Set `DATABASE_URL` and
`FHIR_BASE_URL` only to explicit disposable lab alternatives. Release tools
clear inherited targets and use their own services. `ops/local_services.sh stop`
retires only its configured lab. No release command silently installs Java/HAPI.

From Fabric, provision the exact locked Playwright 1.65.1 and Chromium:

```sh
npm ci --prefix ops --ignore-scripts
(cd ops && ./node_modules/.bin/playwright install chromium)
# On a supported Debian/Ubuntu browser host, explicit system-library setup:
(cd ops && ./node_modules/.bin/playwright install-deps chromium)
```

For other distro images, provision the browser's actual loader libraries and
prove launch/close; the authored package-manager recipes alone do not establish
Chromium support. Preflight restores locked npm modules offline into owned
scratch and launches the cached browser. It reports the explicit setup remedy
on a cold cache. Installed Preview proof is independent of Exam/PG/HAPI:

```sh
node ops/browser/preview.mjs --project /absolute/installed/preview --evidence /private/new-direct.json
python3 build_support/host_inputs.py relay --mode static -- node ops/browser/preview.mjs --project /absolute/installed/preview --evidence /private/new-relay.json --relay
```

The fixture uses an authorized synthetic grant, real PCM→Opus→RTC decoded
997 Hz audio, selected relay pairs and actual PC/ICE/DTLS cleanup. Integrated
`ops/verify_browser.sh --local-relay` uses Exam-issued REST credentials. Existing
remote browser `--relay` remains a distinct HTTPS/two-browser deployment proof.

Physical ENOSPC uses `qualification/with_enospc_fixture.sh` in MedEx and the
byte-identical `ops/with_enospc_fixture.sh` in Fabric. It creates its own 64 MiB
ext4 image, marks the mount and proves its exact loop backing file before
unmount/detach. Arrange only the required narrowly scoped noninteractive mount
operations; do not grant blanket passwordless sudo, format an existing device
or fill an unmarked directory. A supplied fixture is checked before use.
The long soak instead needs an existing owned writable ext4 directory with
capacity; it does not acquire loop privileges. Both full 1740-second soaks run
sequentially, with Preview off and isolated. Never substitute a short smoke.

## Exact artifacts, genuine locks and installed consumers

Commit reviewed source before a release run. Compute the selected plan using
`host_inputs.py plan --repo med_ex|med_fabric --package NAME` (or `--all`).
`detached_artifacts.exs expectations MATRIX PLAN SOURCE_REPOS RELEASED OUTPUT`
resolves candidate HEADs from an explicit JSON map of repository names to clean
absolute checkouts. Pass `-` as RELEASED only when no unchanged released input
is selected. A released bundle supplies `.expectations` keyed by package and
`.packages` containing original archive/provenance paths.

For an unchanged version, use the original Hex tarball and a committed literal
Hex lock. The verifier checks the lock digest, package name, version, registry
and archive digest. Record the corresponding source revision in the input manifest.
Candidates bind the clean
selected commit, actual archive bytes, exact requirements and, for Weld, the
actual prepared bundle. Staging a released archive into a new signed local
registry retains its original provenance; the staging key is not that provenance.

Manual candidate preparation, when both selected source repositories participate:

```sh
# Values below are already resolved, verified local input files.
build_support/prepare_candidates.sh sync /private/new-candidates --selection /private/selection.json --expectations /private/expectations.json --released /private/released-inputs.json --fabric /absolute/med_fabric
# Review real downstream lock deltas and commit them; regenerate current HEAD expectations.
build_support/prepare_candidates.sh verify-locks /private/new-candidates --selection /private/selection.json --expectations /private/expectations.json --released /private/released-inputs.json --fabric /absolute/med_fabric
build_support/prepare_candidates.sh build /private/new-candidates --selection /private/selection.json --expectations /private/expectations.json --released /private/released-inputs.json --fabric /absolute/med_fabric
```

SDK-only preparation omits `--fabric` and never resolves a sibling. For an
archive-backed Fabric lane, supply the exact selected candidate manifest and
independently resolved expectations to its launcher. Verified released upstream
archives need no SDK checkout. A candidate SDK dependency additionally needs its
selected source proof, `--sdk /absolute/med_ex` and
`--sdk-evidence /private/completed-sdk-proof`. That evidence must be produced by
the original clean committed SDK checkout using the same qualification inputs.
Preview needs the SDK `--all` proof; Exam and Handheld need selected `med_ex`
proof. Fabric revalidates the receipts, exact graph, source/prepared/installed
outputs, host/native inputs and artifact identity before making its worktrees.
A PASS log or a supplied source revision alone is insufficient. Keep the
original proof environment, including native overrides and receipt fixture,
until the read-only verification completes:

```sh
build_support/qualify_ecosystem.sh verify-proof --evidence /private/completed-sdk-proof --artifacts /private/selected-inputs.json --expectations /private/selected-expectations.json
```

Source selection never stands in for archive identity or real downstream lock
resolution. `--sdk-evidence` is for selected Fabric runs with `--sdk`,
`--artifacts` and `--expectations`; the full integrated lane produces its own SDK
proof. Full integration uses `--candidates` for retained candidate evidence and
rejects the selected-only `--artifacts` flag.

```sh
# SDK selected/full source, prepared and installed proof:
build_support/qualify_ecosystem.sh release --package med_ex_rtc --evidence /private/new-rtc
build_support/qualify_ecosystem.sh release --all --released /private/released-inputs.json --expectations /private/sdk-expectations.json --evidence /private/new-sdk

# Fabric archive-backed selection and complete integration:
bash ops/qualify_release.sh --package mf_preview --artifacts /private/preview-inputs.json --expectations /private/preview-expectations.json --sdk /absolute/med_ex --sdk-evidence /private/completed-sdk-proof --evidence /private/new-preview
bash ops/qualify_release.sh --all --released /private/released-inputs.json --volume /private/owned-ext4 --evidence /private/new-integration
```

The manifest schemas are `medfabric.detached_inputs.v3` and
`medfabric.detached_verified.v3`. Exact `selection`, `expected_keys` and per-entry
`origin` bind the scope. The verifier derives closure from the six-package
catalog rather than trusting arbitrary manifest keys. It rejects extra/missing
entries, wrong hashes/revisions, wrong requirements, source selectors, mismatched
Weld proof, stale locks and wrong installed roles. Both repos reuse the same
`archive_registry.exs` for signed staging and exact third-party lock checks.
No signature/origin/TLS verification is disabled. Combined consumers belong only
to integrated qualification. Installed behavioral checks load actual package
modules and verify every file/mode and compiled source origin before use.

Both welded artifacts use their own repository's `tools/maintainer`:
`build_support/prepare_qualification.sh NEW_EVIDENCE` executes installed Weld
help/setup/plan/project/prepare and records real paths. Do not hand-write
projections, current pointers or bundle IDs. Exam preparation consumes the
qualified upstream registry context; it does not use the SDK maintainer.
`with_registry MATRIX MANIFEST EXPECTATIONS NEW_EVIDENCE LOCKS_JSON -- COMMAND`
on the detached verifier provides that context in a single Fabric checkout.

## Focused gates, full qualification and resume

The SDK runner is the only dependency scheduler and receipt owner. Fabric's
integrated launcher prepares clean private worktrees and genuine candidates,
then invokes that runner. `ops/qualification_leaf.sh` runs one declared Fabric
leaf; it does not invent dependencies, decide receipt reuse or issue a complete
release verdict. The matrix records each gate's source pathspecs, package and
host inputs, prerequisites, actual command, required outputs, mode, fixtures
and deadline. `command-plan.json` records the fully expanded graph and commands.
The selected diagnostic plan is retained separately as `active-command-plan.json`.

Run cheap offline checks and focused failure reproduction first. Independent
focused leaves include `fabric-open-deadline`, `fabric-control-retry`,
`fabric-root-policy`, `fabric-store-effect-lock`, `fabric-pg-observer`,
`fabric-timing-collector`, `fabric-exam-effects`, `fabric-exam-enospc` and
`fabric-handheld-enospc`. Root policy includes owner death, fail-stop poisoning,
root budget and pinned chunk reclamation. Effect isolation includes real
blocked file sync, concurrent audio and ECG, short control operations and
crash/restart reclamation. The PG regression uses two real sessions and the
observer self-test holds a real row lock. No simulated result satisfies them.

Every focused source leaf that consumes the SDK creates its own clean Fabric
source context pointing at the explicitly supplied clean SDK checkout. It
resolves that context's real lock, checks it, runs the selected test files and
retains the active lock. `fabric-projects` uses the same selected context for
full project setup, locked setup, formatting, strict compilation, tests, Credo,
Dialyzer and documentation; it preserves all actual context locks. Default Hex
source coverage is a separate explicitly declared matrix cell.

For example, from Fabric, run a focused source leaf in a new private evidence
bucket; service leaves provision only their declared owned services:

```sh
ops/qualification_leaf.sh fabric-root-policy \
  --sdk /absolute/med_ex --evidence /private/focused-root
ops/qualification_leaf.sh fabric-store-effect-lock \
  --sdk /absolute/med_ex --evidence /private/focused-lock
ops/qualification_leaf.sh fabric-exam-enospc \
  --sdk /absolute/med_ex --evidence /private/focused-enospc
```

These direct leaves retain proof for diagnosis. The full SDK/Fabric runners
create the authoritative receipts. A selected `--gate` runs that gate and its
prerequisites. After the short checks, resume the same graph without `--gate`
to complete its required closure:

```sh
# From SDK: resume preserves the saved release selection and mode.
build_support/qualify_ecosystem.sh resume \
  --evidence /private/new-sdk --gate sdk-source-vectors
build_support/qualify_ecosystem.sh resume --evidence /private/new-sdk

# From Fabric: retain the same candidate and independent expectation inputs.
ops/qualify_release.sh --all --sdk /absolute/med_ex \
  --candidates /private/candidates --expectations /private/expectations.json \
  --volume /private/owned-ext4 --evidence /private/new-integration \
  --gate fabric-projects
ops/qualify_release.sh --all --sdk /absolute/med_ex \
  --candidates /private/candidates --expectations /private/expectations.json \
  --volume /private/owned-ext4 --evidence /private/new-integration \
  --resume
```

A release resume never changes into the unrelated `full` diagnostic mode.
`--from STAGE` is a diagnostic entry and cannot issue complete
qualification; use named gates and `--resume` for the integrated graph. Release
mode rejects `--fix-format`. Worktree cleanup retains actual changes for review
and never silently commits them.

Leaf reuse is bound to declared relevant source bytes, actual consumed package
archives, genuine locks and prepared inputs, measured host/tool inputs, command
and dependency receipts. A reporting-only commit can reuse unrelated expensive
leaves, while a changed Exam archive invalidates every actual consumer of those
bytes. Missing or changed required outputs invalidate a receipt. Concrete mandatory proofs are
declared per leaf and their recorded SHA-256 values are verified before a new
receipt is written. Existing logs,
failed child status, argv/cwd and attempt evidence are retained. Replaced
artifact or fixture input paths preserve the saved package selection and archive
prior plans; only consumers of changed inputs rerun. The SDK and
Fabric real-entry regression tests exercise two-commit resume; candidate tests
also execute the actual archive reconciliation and rebuild functions.

Before and after final reporting, the runner recomputes every prerequisite's
current input and verifies all required output bytes. Candidate manifests must
still match clean current source HEADs. Final preflight is fresh and exact for
the selected source, package closure and matrix; a reusable leaf's narrower
input identity cannot satisfy this final provenance check. Only then is the
pending verdict promoted to `release-verdict.json` or `ecosystem-verdict.json`.
Partial, diagnostic, failed, interrupted or unknown-cleanup runs cannot produce
a new complete verdict.

The source matrix has eighteen independently resumable leaves:
`fabric-source-{default,direct,live,full,prepared,registry}-{exam,handheld,preview}`.
A failed Preview cell does not discard successful Exam or Handheld cells.
Each selected context is isolated; no process rewrites a shared selector while
another source variant runs. Registry contexts use the same signed registry
implementation and exact archive provenance checks as installed qualification.

The full installed graph covers `fabric-installed-{exam,handheld,preview}`,
`fabric-browser`, `fabric-browser-relay`, `fabric-preview-{direct,relay,private}`,
paired open/restart/fault cases, command recovery and each physical fault seam.
`fabric-native` runs the complete native acceptance suites. Long leaves are
`fabric-soak-off`, `fabric-soak-isolated`, `fabric-reconnect-400` and
`fabric-reconnect-1700`; all capture 1,740 seconds, with controlled reconnects
at the declared 400- or 1,700-second point. Full selected source quality is a
prerequisite of these long leaves. External Weld CI/minimum-toolchain and remote
publication smoke nodes are separately selected; they are not hidden extra
repositories in the Med full graph. Artifact assembly uses each repository's
actual locked maintainer.

## Short installed diagnosis and observed performance

`fabric-soak-diagnostic` is an explicit 60-second installed candidate leaf. It
uses the same signed registry, native executable, media observer and async
collector as long runs, but is excluded from their required dependency closure.
It cannot satisfy a 1,740-second baseline or controlled reconnect gate:

```sh
ops/qualification_leaf.sh fabric-soak-diagnostic \
  --sdk /absolute/med_ex --artifacts /private/candidates/candidate-inputs.json \
  --expectations /private/expectations.json --volume /private/owned-ext4 \
  --evidence /private/short-installed
```

The bounded async timing collector does no JSON encoding or filesystem I/O in
production telemetry emitters. Its durable sidecar begins incomplete, records
capacity, pending/written/dropped events, and becomes complete only after drain,
flush and sync. Killing its owner cannot erase that initial evidence. The
`fabric-timing-collector` leaf tests overflow and abrupt loss and measures
unattached versus attached emission cost on the exact selected Exam BEAM and
active lock. Those timings are measurements, not portable hardware thresholds.
Production spans retain operation, connection and attempt correlation and a
bounded failure cause without clinical values.

Owned PostgreSQL 18 instances enable lock-wait logging and a 150 ms deadlock
threshold with PID/transaction log fields. `fabric-pg-observer` qualifies the
persistent bounded observer against an actual held lock. Reports distinguish
real waiter/blocker relationships and `pg_locks.waitstart` from activity/query
age; dropped, unobserved or incomplete observations are not evidence of no wait.

Optional syscall and off-CPU evidence can wrap a real command with:

```sh
python3 ops/trace_capture.py --output /private/new-trace --perf -- COMMAND ARG
```

The observer probes capabilities before executing the command exactly once. It
retains actual backing mount/device, wall/monotonic alignment, bounded trace
summary, loss counts and explicit unavailable status when ptrace or perf cannot
run. A missing observer never invents a syscall count or proves a fast sync.

From the current MedEx checkout, use its reconnect driver against separate
clean baseline and candidate checkouts, with new independent evidence and build
contexts for each. The target supplies all storage code; no old storage reader
is included in the driver:

```sh
elixir qualification/benchmark_reconnect.exs --checkout /absolute/baseline \
  --evidence /private/baseline-reconnect --groups 1671,7300
elixir qualification/benchmark_reconnect.exs --checkout /absolute/candidate \
  --evidence /private/candidate-reconnect --groups 1671,7300
```

Reports record target HEAD, exact driver/worker/lock/toolchain identities,
checkpoint distributions, retirement, confirmation, prepare, successor open and
first durable ACK phases, actual file API counts/bytes, and writer/observer
heap/mailbox peaks. Warm qualification requires zero historical reads, links
and syncs across retirement through first ACK. The fresh-parser cold measurement
explicitly retains the host page cache. Kernel syscall/off-CPU observations,
when available, remain separately identified. Children stream original logs to
private evidence and are bounded by the shared owner-bound process supervisor.

A controlled reconnect report records produced, locally spooled, server-durable
and confirmed wire positions before, during and after the actual TLS disconnect,
plus a new generation and replay-settled time. The source must continue while
transport is quiescent, replay must settle within 20 seconds, and near-end
capture must finish before its guardrail. Isolated Preview must continuously
prove the selected RTP audio stream's packet, byte, decoded-sample and fixture
content progress, distinguish silence and concealment, and preserve its first
failure even if the clinical recording later passes.

## Physical power-loss boundary

The software verdict explicitly records physical power-loss coverage as
`NOT RUN`. The separately selected `sdk-power-loss` gate uses the implemented
disposable QEMU guest fixture, source-boundary workload, unclean disk images and
independent v4 audit. Missing image, sealed guest manifest, SSH key or hypervisor
capabilities produce retained blocked evidence and exit 77, not a pass or a
simulated fallback. See the SDK [disposable guest qualification guide](https://github.com/nshkrdotcom/med_ex/blob/main/guides/power_loss_qualification.md) for exact
image provenance and the real command. The QEMU gate interrupts guest RAM/page cache while the physical host remains
powered; it does not establish physical host power-cut behavior. A capability
probe alone is never a power-loss qualification result.

Final tracking, tags, official publication and deployment require separate owner
authorization after successful qualification. Inspect actual installed Weld help
before `verify`, `status` or `track`. Refresh the Hex smoke lock only from genuine
official releases. No software test establishes physical power-loss, real sensor
calibration, deployment security or clinical intended-use qualification.
