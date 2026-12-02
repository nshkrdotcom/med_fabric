# Coordinated current release and qualification

## Fixed package train

SDK API, acquisition wire, journal/index, Fabric manifest/schema and Handheld
spool are at revision 3. MEX1/MEJ1 binary framing and Weld's own v2 composition/evidence
formats retain their identities because those formats have not changed.

| Package | Version | Construction | Runtime ecosystem dependencies |
|---|---|---|---|
| med_ex | 0.5.0 | Weld package projection | none |
| med_ex_opus | 0.4.0 | Direct Mix | none |
| med_ex_rtc | 0.3.1 | Direct Mix package | none |
| mf_exam | 0.4.0 | Weld monolith | med_ex ~> 0.5.0 |
| mf_handheld | 0.4.0 | Direct Mix | med_ex ~> 0.5.0 |
| mf_preview | 0.4.0 | Direct Mix | med_ex ~> 0.5.0, Opus ~> 0.4.0, RTC ~> 0.3.1 |

RTC 0.3.1 separates peer authority leases from packet freshness. The current
release entries are dated 2026-12-01. The release matrix and package versions
identify the candidate train independently of the changelog dates. Domain,
Store and Interop are private source components of Exam. The Fabric root is
a source coordinator, not a public package. Exactly six public packages,
two Weld artifacts and four direct Mix packages remain. No old API/format,
version dispatch, compatibility layer or migration is shipped.

## Source preparation and real toolchain

Commit the source and dependency locks you intend to qualify in sibling
`med_ex` and `med_fabric` checkouts. The runner takes the two current HEAD
commits and creates private detached worktrees. Uncommitted edits and local
`.mix_sources.json` files stay in the original checkouts.

## Run qualification

From the Fabric checkout:

```sh
bash ops/qualify_medex_0_5_fabric_0_4.sh --preflight
bash ops/qualify_medex_0_5_fabric_0_4.sh
```

If TURN is available through a private coturn copy, add
`--turnserver /path/to/turnserver` to either command. The runner uses that
executable only for the current invocation. It prints the log path first.
The default evidence directory is new and private, under `${TMPDIR:-/var/tmp}`.
Use `--evidence NEW_DIR` to select a different location outside the checkouts.
Soak storage defaults to a directory in the evidence root on ext4. Supply
`--volume OWNED_EXT4_DIRECTORY` if the evidence filesystem is unsuitable.

The versioned runner verifies the release matrix and the six package
`VERSION` files before building. Host preflight passed on Ubuntu 26.04.1 LTS
x86-64 under WSL2. Full qualification and a native Ubuntu Server run remain
unverified. Use Linux with `/proc` and run as an ordinary user. The runner
records the host, tool versions and both commit IDs in the evidence log.

Preflight requires the versions in `.tool-versions`, PostgreSQL 18 server
tools, a local Docker daemon and the pinned HAPI image, coturn, Playwright
Chromium, and the pinned libopus archive and shared decoder. The versioned
script's `--help` lists prerequisites. Failures include the missing input
and setup guidance. Provision Chromium from the Fabric checkout with:

```sh
npm ci --prefix ops
npm exec --prefix ops -- playwright install chromium
```

Provision any missing host libraries separately. The runner restores the
locked npm dependencies in its worktree, then requires Chromium to launch.
The Opus 1.5.2 archive defaults to the `med_ex_opus` cache. Set
`MED_EX_OPUS_TARBALL` to an absolute override if needed. The expected SHA-256 is
`65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`.

The disk-full helper provisions its own 64 MiB ext4 image. It uses
noninteractive `sudo` to attach and mount the loop device, set the test root's
ownership, then unmount and detach it. It checks the device and backing file
before cleanup. Both the full run and `--preflight` exercise this lifecycle
before builds or tests. The runner checks dependencies without installing
system packages.
The runner clears inherited service targets and Mix path overrides in its own
process and refuses a host with production Exam configuration. The service
runners create private databases and containers.

| Stage | Required scope |
|---|---|
| prerequisites | Exact tools/native inputs; independent shell/Python/C/Node checks; current golden vectors; real pinned Opus compilation/protocol; asset hashes |
| dependencies | Genuine dependency resolution; warnings-as-errors compilation in dev/test/prod; private boundaries and maintainers |
| static | Actual formatter check, strict Credo, nonempty Dialyzer inventory, ExDoc warnings-as-errors, compiled API and architecture proof |
| fast | Ordinary SDK/provider/private/Fabric unit and contract tests; tooling tests; isolated fast PostgreSQL integration |
| candidates | Real MedEx candidate Weld first; genuine downstream locks; provisional six-artifact build; installed standalone S9 and independent emitted artifact/WAV verification |
| slow | Sequential optimized SDK/Fabric consumer/source lanes including actual Opus startup deadlines; bounded ordering model; physical ENOSPC; RTC TURN; independent clinical core host; full native/fault/browser/HAPI/detached suite; sequential 1740-second ext4 soaks with Preview off and isolated |

The default complete run may take hours on a cold machine, especially PLTs,
compilation, candidate consumers and service startup. The two clean soaks alone
capture 58 minutes. Stages have finite command deadlines. The driver verifies the native and soak report contracts; log text, partial
reports and omitted tests are insufficient. Both long soaks run last and sequentially.

## Debugging, formatting and locks

Use `bash ops/qualify_medex_0_5_fabric_0_4.sh --from static --fix-format` for a diagnostic
run starting at formatting. The repair uses the same file inventory as the
formatter gate. All `--from` and `--fix-format` runs are diagnostic.
The runner keeps any source or lock changes as `med_ex.patch` or
`med_fabric.patch` in the evidence directory before it removes the worktrees.
Review and apply the relevant patch in the original checkout, then commit the
changes and run the default command again.

If the signed candidate registry changes Fabric locks, the run stops with the
Fabric patch and candidate directory. Review and commit the lock changes, then
start a fresh default run with `--candidates RETAINED_DIR`. Lock digests are
checked against the new worktree. Candidate evidence from a different MedEx
source commit requires regeneration.

## Candidate construction and installed proof

The maintained manual construction sequence remains available:

```sh
cd /absolute/path/to/med_ex
build_support/prepare_candidates.sh sync /private/new-candidates
# Review and commit only the genuine downstream lock changes.
build_support/prepare_candidates.sh build /private/new-candidates
```

Use `med_ex/tools/maintainer` as the Weld invoker for both manifests. The actual
preparation helpers run installed Weld help, setup, plan, project and prepare,
and retain actual bundle identities. Only the SDK projection is tracked by its
existing preparation helper. Never hand-create or modify generated projections,
current pointers, bundle IDs, archives or resolution entries.

MedEx's candidate Weld precedes downstream installed qualification. A provisional Exam Weld constructs the `mf_exam` archive for qualification.
It does not finalize the Fabric release. Final Weld preparation, tracking,
tagging and release require all mandatory gates and resolution of defects.

`candidate-inputs.json` uses the existing `medfabric.detached_inputs.v2` tooling
contract. It contains exactly six package archive paths, outer SHA-256 hashes,
source revisions, construction kinds and actual prepared-release records for
the two Weld artifacts. These are measured identities, not hand-written examples.
The detached verifier checks metadata, dependencies, every source file and
executable mode. Installed consumers use ordinary exact-version Hex dependencies
and an isolated signed registry, with signature/origin/TLS checks enabled.

The source-consumer matrix covers standalone base, either independent optional
provider and both, plus base direct/live/full/prepared/tracked/Git/archive/
registry forms without inventing provider projections. Fabric native qualification
uses distinct Exam, Handheld and Preview processes, then real detached releases.
A combined resolver smoke is additional proof, not production topology.

S9 copies `examples/standalone_owner` into a new external Mix project, resolves
only `med_ex`, verifies every installed archive file and compiled source path,
executes the owner tests, captures the documented recorded software stereo trace,
and verifies actual native objects, receipts, terminal index, event-only values
and odd/even WAV output with the independent Python reader. The deterministic
recording is an integration fixture; it is not an OEM hardware acquisition claim.
All golden vectors are current-format values; no prior-format parser exists.

Precise internal fault boundaries use an explicitly labelled in-memory test
build under `ops/handheld/fault_build.exs`. Original source and instrumented BEAM
hashes are retained. Production packages contain no fault selector. Separately,
unchanged installed candidates undergo real process, DB, network, filesystem and
native faults. Both clean long soaks use unchanged installed bytes. A test-build
result is never reported as proof of unchanged runtime bytes.

## Final human release sequence

1. Resolve every failing or unperformed mandatory software gate on the actual
   pinned host. Commit reviewed source, genuine locks and any formatting repair.
   Retain exact evidence outside the checkouts.
2. Run the default complete qualification from the beginning on those exact
   identities. Confirm all six stage statuses, exit zero, complete native/soak
   reports and unchanged source/archive hashes. A diagnostic result is insufficient.
3. With both repositories clean, use the real maintainer/Weld commands and the
   preserved qualified upstream inputs to finalize the Fabric Weld. First inspect
   `mix weld help verify`, `prepare`, `status` and `track`; use absolute manifests
   and the sole `mf_exam` artifact. The existing Fabric preparation entry point is
   `build_support/prepare_qualification.sh SDK_ABSOLUTE NEW_PRIVATE_EVIDENCE_DIR`.
   Verify the resulting source, bundle and archive identity against the qualified
   candidate. Any changed bytes require renewed affected and complete qualification.
4. Complete release tags/notes and any official dependency resolution only under
   explicit owner authorization. Publish only the six qualified new versions;
   never republish the existing RTC 0.3.0 release. Check availability first.
   Verify actual official downloaded bytes, then resolve downstream official
   locks with real Mix. A registry/lock/artifact change invalidates the corresponding
   candidate proof and requires requalification before downstream publication.
5. After authorized publication, run official installed/detached qualification.
   Refresh `examples/hex_smoke/mix.lock` only against real official releases and
   commit that actual result. Do not fabricate the prepublication smoke lock.

For step 3, keep the qualified candidate bytes in the registry context while
running the actual Fabric preparer. Both evidence directories below must be new:

```sh
cd /absolute/med_ex
build_support/check_consumers.sh --registry \
  --registry-manifest /private/candidates-01/candidate-inputs.json \
  --evidence /private/final-fabric-registry -- \
  /absolute/med_fabric/build_support/prepare_qualification.sh \
  /absolute/med_ex /private/final-fabric-weld
```

After the installed Weld verification prerequisites and exact identity comparisons
pass, track the actual returned bundle through the existing command:

```sh
cd /absolute/med_ex/tools/maintainer
mix weld help verify
mix weld help status
mix weld help track
bundle=$(cat /private/final-fabric-weld/bundle-path)
bundle_id=${bundle##*/}
test "${#bundle_id}" -eq 64
mix weld track \
  --manifest /absolute/med_fabric/build_support/weld.exs \
  --artifact mf_exam --identity "$bundle_id" \
  --branch projection/v2/mf_exam
```

The new registry invocation has a new private URL/key; preserve its new evidence
and verify that actual resolved package bytes remain identical. Tracking is a
later human-run projection-branch action. It does not publish the package or
replace the preceding complete qualification. The engineering handoff in the
Fabric root records the preparation, debugging and cleanup sequence from the
implementation snapshot. Use the current package matrix and actual qualification
evidence for release decisions.

Candidate construction does not publish a package. Verify that the selected
version is available in the public registry before authorized publication. Remote Git equality/publication gates
require actual authorized remote refs; they cannot be manufactured locally.
Weld's own independent CI/minimum-toolchain gates remain the responsibility of
that tool's release, not an extra product in this train.

## Limits of qualification

A complete software run establishes only its exact modeled, tested and measured
scope. The bounded ordering model records its finite states/transitions and fails
if exploration is incomplete. Stronger formal proofs require an explicit model
scope and assumptions; they do not belong in production architecture.

Physical power cuts require the named media/controller/filesystem/mount/cache,
actual interruptions at durability barriers and comparison against prior source
witnesses. Hardware qualification requires the real device/firmware, clocks,
calibration, Bluetooth/USB/network behavior, thermal/power/storage conditions and
supported workload. Deployment qualification requires security/privacy/retention,
backup/restore and responsible operational owners. Clinical validation requires
named intended use and approved modality-specific timing/loss/alignment criteria.
No software soak, fsync protocol, hash or process kill establishes those claims.

Use only fresh current DB/root/spool namespaces. Preserve existing evidence;
there is no migration, old-data reader, destructive reset or mixed-version mode.
