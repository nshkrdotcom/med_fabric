# Engineering handoff — Fabric 0.5.0 source implementation

This file supersedes the preceding release-train handoff. Use the committed
source, current release matrix and actual local evidence. This snapshot has not
been compiled or qualified with Elixir/OTP. No dependency lock, Weld output,
release receipt, package archive identity, remote ref or publication is asserted.

## Work completed in source

P0 recorded the exact parent trees and preserved historical refs. P1/P2 adopt
MedEx's shared signal/observation/planner/binder and strict UID/root capability;
the duplicate Exam and Handheld UID modules are removed. P3 injects control
admission and routes managed reads through the effect pool. P4 adds request-owned
playback capacity, same-FD bounded manifest reads, absolute finalizer deadlines,
reconciliation and reuse of proved unused settlement fences. P5 requires RTC
0.3.2 and implements Preview/Gateway close budgets and physical cleanup proof.
P6 fixes explicit-context expiry and adds deterministic fault tests. P7 implements
selected/source/installed release paths, exact provenance, shared host/native
setup, original released Opus handling and installed direct/relay media proof.

All six public boundaries remain; Domain, Store and Interop remain private.
Clinical policy, FHIR delivery, acquisition v3, receipt/cursor behavior, journal,
root recovery, Handheld spool and the original regression corpus are retained.
SQL, SVG, golden bytes and the three browser JS bytes are unchanged. Asset
revision is 0.5.0; the JS SHA-256 pins remain their actual existing values.

## Evidence gates still open

- PostgreSQL 18 serialized JSONB expansion and peak-resource proof: the candidate
  128 MiB body cap is not enforced in production. Store.manifest/5 and
  AcquisitionManifest.promoted/5 remain single implementations until the
  measured cap and atomic caller/export replacement are qualified. Test-only
  instrumentation exercises the proposed /6 bounded query now.
- Actual OTP busy-Port evidence: Opus production remains 0.4.0. Apply the
  specified known-refusal/no-ID-consumption behavior and Preview drop handling
  only if the real gate supports it; then decide 0.4.1 and update both matrices.
- Feed/Gateway ETS repair and readiness alternatives: deterministic barriers and
  churn harnesses exist. Run them against the pinned parent and current source;
  apply only the minimal evidence-supported production repair.
- Elixir format/compile/ExUnit/Credo/Dialyzer/ExDoc, PostgreSQL faults, actual RTC
  socket/native teardown, Chromium, privileged ext4 and both long soaks require
  the pinned host. Static syntax checks do not qualify those behaviors.

## Entry points

Read [release and host setup](guides/releasing_exam.md) and
[resource qualification](guides/resource_qualification.md). The actual launcher
is `bash ops/qualify_release.sh (--package NAME | --all) --evidence NEW_DIR`.
Use `--preflight` for selected prerequisites. Selected installed runs take
`--artifacts` and independent `--expectations`; a candidate SDK dependency needs
its own completed `--sdk-evidence` proof and `--sdk` checkout, while original
released upstream archives need no sibling. The SDK `verify-proof` command
rechecks actual receipts and source/prepared/installed output identities.
The full integrated lane keeps all six artifacts and both 1740-second soaks.

`build_support/prepare_qualification.sh NEW_EVIDENCE` invokes this repository's
own maintainer/Weld boundary. The detached verifier provides `expectations`,
`inputs`, `installed`, `registry` and `with_registry` commands. Never fabricate
locks, bundle IDs or provenance. Inspect actual installed Weld help before
final tracking. The old version-specific launcher is removed without a wrapper.

`ops/installed_contracts.exs` loads actual installed modules before export checks;
it also runs existing Handheld behavior and the physical ENOSPC suite from a
verified consumer. `ops/browser/preview.mjs` runs direct/relay decoded-audio proof
without Exam or PostgreSQL. Physical Exam and Handheld tests require the same
marked, owned loop fixture as the SDK. Native default payload expectations and
the separate private libSRTP route are both mandatory where selected.

See `IMPLEMENTATION_LEDGER.md` for final source-file dispositions and actual
static checks. This is a source status document, not a qualification receipt.
