# Coordinated current release and qualification

## Fixed package train

Revision 4 of the architectural design is authoritative. Current SDK API,
acquisition wire, journal/index, Fabric manifest/schema and Handheld spool are
revision 3. MEX1/MEJ1 binary framing and Weld's own v2 composition/evidence
formats retain their identities because those formats have not changed.

| Package | Version | Construction | Runtime ecosystem dependencies |
|---|---|---|---|
| med_ex | 0.5.0 | Weld package projection | none |
| med_ex_opus | 0.4.0 | Direct Mix | none |
| med_ex_rtc | 0.3.0 unchanged | Existing direct Mix package | none |
| mf_exam | 0.4.0 | Weld monolith | med_ex ~> 0.5.0 |
| mf_handheld | 0.4.0 | Direct Mix | med_ex ~> 0.5.0 |
| mf_preview | 0.4.0 | Direct Mix | med_ex ~> 0.5.0, Opus ~> 0.4.0, RTC ~> 0.3.0 |

The five new release entries are dated 2026-11-28. RTC is a regression target,
not a new release. Domain, Store and Interop are private source components of
Exam; the Fabric root is an empty coordinator. Exactly six public packages,
two Weld artifacts and four direct Mix packages remain. No old API/format,
version dispatch, compatibility layer or migration is shipped.

## Source preparation and real toolchain

Use sibling `med_ex` and `med_fabric` checkouts with the pinned `.tool-versions`
(Elixir 1.20.5, OTP 29.1.2 and Node 24.19.0). Build tools, Python, Git, OpenSSL,
PostgreSQL 18 server tools, a system libopus shared decoder for the independent
protocol oracle, Docker, coturn and the locked Playwright/Chromium
installation must already exist. Provision the digest-pinned HAPI image used
by `ops/qc_services.sh` and the pinned libopus 1.5.2 archive. The latter must have
SHA-256 `65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`.
Set `MED_EX_OPUS_TARBALL` to its absolute path. Do not substitute a system codec.

Run ordinary source setup and checks using the existing root Mix/Blitz tasks.
`mix setup` performs genuine dependency resolution; `mix setup --locked` is
valid only after the actual locks are resolved. Source-selected Fabric contexts
have their own deps/build/lock paths and do not rewrite the normal package
locks. Never hand-edit checksums, generated projects or Weld receipts.

Review all source and dependency changes and commit them yourself before a
complete release run. Do not stage `med_fabric/ops/qualify_v4_release.sh`; it is a
temporary qualification driver. No implementation or qualification tool should
make a source commit on your behalf. Normal publication and activation require
separate authorization.

## Comprehensive driver

The temporary `ops/qualify_v4_release.sh` in Fabric executes both repositories.
It prints its exact `tail -F -- .../qualification.log` command first. Run that
command in a second terminal. The primary terminal prints stage summaries and
the failing command; the consolidated log contains underlying output and actual
exit statuses. Timeouts and every missing mandatory gate fail the run.

From the Fabric root:

```sh
export MED_EX_OPUS_TARBALL=/absolute/path/opus-1.5.2.tar.gz
bash ops/qualify_v4_release.sh \
  --evidence /private/new-complete-evidence \
  --candidates /private/new-candidates \
  --volume /mnt/owned-ext4-qualification \
  --enospc-root /mnt/disposable-med-ex-enospc
```

Both evidence roots must be new, private and outside the checkouts. Soak storage
must be an owned writable ext4 directory. ENOSPC requires its own **empty,
dedicated ext4 loop mount**; it must not contain source, evidence or real data.
The existing `storage_enospc_test.exs` fixture requires the exact regular marker
`.med-ex-enospc-fixture.json` containing `schema: "medex.enospc_fixture.v2"`, the
absolute `mount`, actual `/dev/loopN` `source`, and `max_fill_bytes` between
1 MiB and 1 GiB. Provision this disposable mount deliberately on the qualification
host; the driver never creates a loop device or accepts an ordinary data volume.
The fixture marker version is a tooling identity, not a historical data reader.

Unset inherited database/service targets, deployment configuration, source
selectors and Mix path overrides. The driver refuses these targets rather than
assuming localhost data are disposable. Existing service tooling creates fresh
private clusters, databases, credentials, roots and containers; cleanup operates
only on those owned resources. Core-host qualification creates two new databases
inside one such verified cluster. No existing schema is dropped or reset.

| Stage | Required scope |
|---|---|
| prerequisites | Exact tools/native inputs; independent shell/Python/C/Node checks; current golden vectors; real pinned Opus compilation/protocol; asset hashes |
| dependencies | Genuine dependency resolution; warnings-as-errors compilation in dev/test/prod; private boundaries and maintainers |
| static | Actual formatter check, strict Credo, nonempty Dialyzer inventory, ExDoc warnings-as-errors, compiled API and architecture proof |
| fast | Ordinary SDK/provider/private/Fabric unit and contract tests; tooling tests; isolated fast PostgreSQL integration |
| candidates | Real MedEx candidate Weld first; genuine downstream locks; provisional six-artifact build; installed standalone S9 and independent emitted artifact/WAV verification |
| slow | Sequential optimized SDK/Fabric consumer/source lanes including actual Opus startup deadlines; bounded ordering model; physical ENOSPC; unchanged RTC TURN; independent clinical core host; full native/fault/browser/HAPI/detached suite; sequential 1740-second ext4 soaks with Preview off and isolated |

The default complete run may take hours on a cold machine, especially PLTs,
compilation, candidate consumers and service startup. The two clean soaks alone
capture 58 minutes. Stages have finite command deadlines. The driver does not
claim success from log text, partial reports or omitted tests. It verifies the
existing native/soak report contracts. Both long soaks run last and sequentially.

## Debugging, formatting and locks

Use the explicit repair mode only for diagnosis:

```sh
bash ops/qualify_v4_release.sh --from static --fix-format \
  --evidence /private/new-format-diagnostic \
  --candidates /private/retained-candidates \
  --volume /mnt/owned-ext4-qualification \
  --enospc-root /mnt/disposable-med-ex-enospc
```

`--from prerequisites|dependencies|static|fast|candidates|slow` resumes from that
stage. Every resumed run, including `--from prerequisites`, and every
`--fix-format` run is explicitly **diagnostic only**. It cannot produce complete
qualification. Return the failing stage, escaped command, exit status and
relevant log excerpt for debugging. Fix the source, rerun the smallest relevant
check, review the actual formatter/lock diff, and commit the correction. Then
start a new default complete run against the final committed identities.

Candidate synchronization uses the existing SDK `prepare_candidates.sh _sync`
implementation under the real signed candidate registry after the progressive
source checks. If the five dependent Fabric locks change, the run stops for
review. Commit those genuine changes, then run the default command again with
`--candidates /private/retained-candidates` and a **new** evidence directory.
The retained upstream archives and lock checksum record must still match. A
source change to MedEx requires new upstream candidate evidence. Do not weaken
clean-tree checks, fabricate lock entries or reuse an old PASS for changed bytes.

The temporary driver excludes only its own untracked path from clean-tree checks
through an invocation-local Git configuration. It refuses to run if that script
was committed. It does not edit `.git/info/exclude` or global configuration.
Source selectors it creates are removed only if their exact bytes still match.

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

MedEx's candidate Weld precedes downstream installed qualification. A provisional
Exam Weld is necessary to obtain the real `mf_exam` archive whose bytes will be
qualified. It does **not** complete the final Fabric release train. Final Fabric
Weld/track/tag/release completion remains pending all comprehensive gates and
resolution of every resulting defect.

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
   Keep the temporary driver untracked and retain exact evidence externally.
2. Run the default complete qualification from the beginning on those exact
   identities. Confirm all six stage statuses, exit zero, complete native/soak
   reports and unchanged source/archive hashes. A diagnostic result is insufficient.
3. Remove only the temporary `ops/qualify_v4_release.sh` after saving its evidence
   and command record. It was never part of either intended source commit.
4. With both repositories clean, use the real maintainer/Weld commands and the
   preserved qualified upstream inputs to finalize the Fabric Weld. First inspect
   `mix weld help verify`, `prepare`, `status` and `track`; use absolute manifests
   and the sole `mf_exam` artifact. The existing Fabric preparation entry point is
   `build_support/prepare_qualification.sh SDK_ABSOLUTE NEW_PRIVATE_EVIDENCE_DIR`.
   Verify the resulting source, bundle and archive identity against the qualified
   candidate. Any changed bytes require renewed affected and complete qualification.
5. Complete release tags/notes and any official dependency resolution only under
   explicit owner authorization. Publish only the five new versions; retain the
   existing RTC 0.3.0 release. Check that the new versions are unused first.
   Verify actual official downloaded bytes, then resolve downstream official
   locks with real Mix. A registry/lock/artifact change invalidates the corresponding
   candidate proof and requires requalification before downstream publication.
6. After authorized publication, run official installed/detached qualification.
   Refresh `examples/hex_smoke/mix.lock` only against real official releases and
   commit that actual result. Do not fabricate the prepublication smoke lock.

For step 4, keep the qualified candidate bytes in the registry context while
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
Fabric root gives the full preparation, debugging and cleanup sequence.

This implementation work publishes nothing. A selected version is not evidence
that a public registry slot remains unused. Remote Git equality/publication gates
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
