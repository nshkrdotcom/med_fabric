<p align="center"><img src="assets/med_fabric.svg" width="200" alt="Med Fabric" /></p>

# Med Fabric

<p align="center">
  <a href="https://hex.pm/packages/mf_exam"><img src="https://img.shields.io/hexpm/v/mf_exam" alt="mf_exam Hex version" /></a>
  <a href="https://hexdocs.pm/mf_exam/"><img src="https://img.shields.io/badge/HexDocs-documentation-blue" alt="mf_exam HexDocs documentation" /></a>
  <a href="https://github.com/nshkrdotcom/med_fabric"><img src="https://img.shields.io/badge/GitHub-med_fabric-345366" alt="GitHub repository" /></a>
  <a href="https://github.com/nshkrdotcom/med_fabric/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
</p>

Med Fabric is an Elixir reference host for connected clinical acquisition,
evidence verification, review and delivery of accepted observations. Built on
[MedEx](https://github.com/nshkrdotcom/med_ex), it combines authenticated device
and browser acquisition, durable technical recording, a pure clinical domain,
PostgreSQL-backed application state, FHIR R4 interoperability and optional
isolated real-time media.

MedEx provides waveform, measurement/status, timing, receipt and storage
contracts. Fabric owns application protocols, patient/encounter/source
association, authentication, clinical decisions, application durability and
delivery. Browser microphone and paired audio/ECG share one recording path;
PLX spot checks retain discrete measurement events, and manual pulse entry
produces evidence for a separate clinician decision.

> **Compatibility.** Med Fabric 0.6.1 pairs with MedEx 0.7.1. Capture
> storage, stream indexes, root markers and acquisition manifests use revision 4;
> acquisition wire, receipts, SQL and immutable source spool remain revision 3.
> Fresh capture roots are required; no earlier storage reader or automatic
> migration is provided.

## Packages

| Public package | Version | Construction | Purpose | Registry / docs |
|---|---|---|---|---|
| mf_exam | 0.6.1 | Weld composition | Clinical host with private Domain, Store and Interop | [Hex](https://hex.pm/packages/mf_exam) / [HexDocs](https://hexdocs.pm/mf_exam/) |
| mf_handheld | 0.6.1 | Direct Mix | Device source, bounded durable spool and uploader | [Hex](https://hex.pm/packages/mf_handheld) / [HexDocs](https://hexdocs.pm/mf_handheld/) |
| mf_preview | 0.6.1 | Direct Mix | Optional isolated Opus/WebRTC monitoring | [Hex](https://hex.pm/packages/mf_preview) / [HexDocs](https://hexdocs.pm/mf_preview/) |

Exam and Handheld require `med_ex ~> 0.7.1` and no media providers. Preview requires
the base and concrete `med_ex_opus ~> 0.4.1`/`med_ex_rtc ~> 0.3.3`. Domain, Store
and Interop are private source components of the Exam artifact, never public
packages. Exactly two Weld artifacts and four direct Mix packages span both repos.

## Runtime behavior

### Capture and durability

Exam authenticates devices and patients at the transport boundary and
authorizes each immutable checkpoint group under `medfabric.acquisition.v3`.
Staging requires no SQL or filesystem mutation. A short transaction authorizes
one exact effect, storage commits after every SQL lock is released, and a second
short transaction projects the durable receipt. Current authority and connection incarnation are checked again before
acknowledgment. Typed ordinary, urgent, and effect PostgreSQL lanes enforce
session durability and encounter-first row locking without SQL shadow permits.
Unknown filesystem or database outcomes retire the writer; recovery requires
proof that outstanding effects have stopped.
Browser buffers are confined to the current page, with no offline continuity
claim after page loss.

Finalization closes source admission (`settlement_pending`), freezes one
bounded immutable input (`finalizing`), verifies files outside SQL locks and
promotes one content-addressed manifest (`sealed`). Blocked states preserve
evidence; polling reads persisted progress. Handheld retains per-stream batches
until it has persisted exact acknowledgment witnesses. Browser capture uses a 30-buffer transfer pool. Its hello caps the offer at 28
operations, and stream open caps it again at the writer's 16-operation limit.

### Native review and delivery

Domain validates evidence and selections; Store commits the native decision,
immutable observations and delivery intents in one transaction. Interop maps
committed observations to FHIR R4. The outbox pins the resource, external
identifier and destination and distinguishes blocked, unresolved, retryable,
conflict and confirmed outcomes. A mapping or delivery failure cannot undo
valid native acceptance.

Verified manifest/index/segment routes serve exact bounded bytes.

### Optional media

Optional Preview
runs in a separate OS BEAM; recording and review do not depend on it. Direct browser talkback
has independent call authorization and cooperating-client renewal/teardown;
server signaling cannot forcibly stop established direct P2P media.

### Capture storage and recovery

Native waveform payloads live in bounded append-only `.mec4` chunks. Each
checkpoint appends one authenticated record and synchronizes the current chunk.
A successor references the exact verified predecessor fence, journal, chunk and
record boundary; reconnect does not copy or hardlink historical segments.
Live retirement hands a root-bound verified prefix to the next attempt. Warm
confirmation reuses that proof only while every file stamp and root incarnation
still agrees; restart or mutation takes the independent cold verification path.

One root owner serializes stream takeover, effect admission, resource reservations
and quiescent maintenance. Its pure `Gate`, `Ledger` and `Control` modules expose
the policy without adding processes. Automatic maintenance starts only after
startup reconciliation. Active writers/readers, every durable SQL receipt,
sealed indexes, predecessor chains, frozen inputs, promoted manifests and any
uncertain or unaccounted evidence prevent deletion. Only positively accounted,
quiescent, receiptless unpublished preparations are reclaimed.

## Guides

- [Architecture, integration diagrams and release evolution](guides/architecture_and_roadmap.md) and the
  [acquisition specification](guides/acquisition_spec_v0_4.md).
- [Browser capture](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/browser_to_record.md), [Handheld demo](guides/handheld_demo.md)
  and [Preview isolation](guides/preview_isolation.md).
- [Media verification](guides/media_verification.md) and
  [clinical core](guides/clinical_core.md).
- [Operations and telemetry](guides/operations_and_telemetry.md),
  [failure matrix](guides/failure_matrix.md) and
  [security and clinical boundary](guides/security_and_clinical_boundary.md).
- [Release qualification](guides/releasing_exam.md).
- [Resource and deadline qualification](guides/resource_qualification.md).

Package entry points: [Exam](apps/exam/README.md), [Handheld](apps/handheld/README.md),
[Preview](apps/preview/README.md) and [MedEx technical documentation](https://hexdocs.pm/med_ex/).

## Development

The six application targets are `core/domain`, `core/store`, `core/interop`,
`apps/exam`, `apps/handheld` and `apps/preview`. The root remains an empty
coordinator: it contributes tooling lint/tests and overview docs to
quality, but is never a Dialyzer target. `tools/maintainer` remains a private
compile boundary. A test path requires explicit `--project`; root-relative
paths are never broadcast into six unrelated projects.

### Root command contract

The Fabric source-development commands use
released Blitz 0.6.0 with advisory CPU and memory admission based on the
available host resources. No fixed project-worker cap or scheduler override
is imposed by the workspace runner.

| Command | Default behavior |
|---|---|
| `mix setup` | Fetch root tooling first, then each application's dev/test/prod dependencies; no upgrade-all. |
| `mix test` | Run all ordinary application suites once, with test compilation and warnings as errors. |
| `mix credo` | Strict Credo in every application, with exact nonempty source-inventory comparison. |
| `mix dialyzer` | Analyze each application's own nonempty BEAM inventory using its existing PLT context. |
| `mix quality` | Format, warning-free dev/test compile, ordinary tests, strict Credo, Dialyzer and docs; include private boundary/root tooling checks. |
| `mix docs` | Build root overview and application documentation with warnings as errors. |

Use `mix setup --locked` only after real locks are resolved; it adds
`deps.get --check-locked`. `mix quality --release` adds warning-free production
compilation. `mix quality --project PATH` repeats only an affected project;
`mix test --project PATH -- test/file_test.exs:42 --seed 0 --max-cases 2` forwards
native test arguments to that project. Native leaf commands remain available
from the leaf directory. Quality/setup reject stray arguments. Root Credo is
always strict; use a native leaf task for deliberately focused lint.

Each project owns its dependency, build, lock and PLT paths. Unset inherited
`MIX_EXS`, `MIX_BUILD_PATH`, `MIX_BUILD_ROOT` and `MIX_DEPS_PATH`.
The root runner invokes native tasks without recursive aliases; startup tests
exercise fetched-but-uncompiled dependencies and real Blitz failure propagation.
A missing expected suite, empty BEAM set or incomplete Credo inventory fails.
Cold PLTs can be slow; valid PLTs are not forcibly rebuilt. Root commands do not
start PostgreSQL, HAPI, TURN, browsers, physical ENOSPC or long capture runs.

These commands require the pinned toolchain. They do not replace the
[release qualification](guides/releasing_exam.md) for installed artifacts,
real services, native media and long soaks.

`.mix_sources.json` is the sole development source selector. Choose trusted paths,
exact Git refs or ordinary/signed registry packages for the three upstream SDK
packages. Internal component paths stay fixed. Example for a sibling checkout:

```json
{
  "med_ex": {"path": "../med_ex"},
  "med_ex_opus": {"path": "../med_ex/extensions/med_ex_opus"},
  "med_ex_rtc": {"path": "../med_ex/extensions/med_ex_rtc"}
}
```

Source contexts isolate deps/build/locks; detached packages use normal Hex
requirements. Release lockfiles use checksums obtained from the package
registry. See the [release guide](guides/releasing_exam.md) for reproducible
source and package verification.

## Operations

Provision fresh revision-3 SQL/spool namespaces and a revision-4 evidence root. Bind immutable
deployment UUID to DB and root, enforce exclusive local service ownership and
verify installed SQL/assets before listener activation. Preserve prior evidence
in approved checksummed offline archives. Restoring an older backup requires
accounting for later irreversible evidence and external writes; otherwise remain
non-writable. No automatic destructive reset or writable restore clone.

Synthetic/reference qualification establishes software behavior, not sensor
calibration or clinical readiness. The package READMEs describe their respective
runtime responsibilities.

**License:** [MIT](LICENSE).
