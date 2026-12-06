<p align="center">
  <img src="https://raw.githubusercontent.com/nshkrdotcom/med_fabric/main/apps/exam/assets/exam.svg" alt="Med Fabric Exam logo" width="200" />
</p>

# Med Fabric Exam

<p align="center">
  <a href="https://github.com/nshkrdotcom/med_fabric/tree/main/apps/exam"><img src="https://img.shields.io/badge/GitHub-mf__exam-345366" alt="GitHub source" /></a>
  <a href="https://github.com/nshkrdotcom/med_fabric/blob/main/apps/exam/LICENSE"><img src="https://img.shields.io/badge/license-MIT-458f8b" alt="MIT license" /></a>
  <a href="https://hex.pm/packages/mf_exam"><img src="https://img.shields.io/hexpm/v/mf_exam" alt="mf_exam Hex version" /></a>
  <a href="https://hexdocs.pm/mf_exam/"><img src="https://img.shields.io/badge/HexDocs-documentation-blue" alt="mf_exam HexDocs documentation" /></a>
</p>

> **Current contracts.** `mf_exam` 0.6.0 pairs with MedEx 0.7.0. Physical
> capture, stream indexes, root markers and manifests use revision 4.
> Acquisition wire, receipt, SQL and source spool contracts remain revision 3;
> no earlier storage reader is shipped.

`mf_exam` 0.6.0 is the Phoenix/LiveView application for authenticated examination
acquisition, evidence verification, clinical review and delivery of accepted
observations to FHIR R4. It uses Fabric acquisition v3 and combines the private
Domain, Store and Interop components in one Weld application. MedEx provides
technical recording and verification; Exam implements the application protocol
and clinical authority.

```elixir
def deps, do: [{:mf_exam, "~> 0.6.0"}]
```

Exam requires Elixir `~> 1.20`, the qualified OTP toolchain, PostgreSQL,
`med_ex ~> 0.7.0`, an immutable deployment UUID and a dedicated service-owned
artifact root. Use fresh revision-3 SQL and revision-4 artifact namespaces.
Startup refuses an incompatible schema, deployment identity or unexplained
artifact inventory. It performs no destructive reset or migration.

## Acquisition and evidence

| Source | Authority and evidence |
| --- | --- |
| Paired Handheld | Enrolled device and clinician grant; native audio and ECG |
| Browser microphone | Patient session and server-created acquisition; volatile page-local PCM |
| PLX spot check | Canonical measurement events and exact collection inventory |
| Manual pulse | Native immutable manual evidence, then a separate review decision |

Exam stages validated frames without SQL or filesystem work. For each protected
checkpoint, it authorizes one immutable group, submits it under the original
admission cutoff after releasing all SQL locks, then projects the conclusive
result in a second short transaction. The root stream gate retains physical
custody throughout. Only the
nine-field durable receipt can acknowledge source evidence. A stream terminal
records that same receipt plus its disposition; final index verification occurs
later in a bounded worker.

Finishing an acquisition returns `settlement_pending` or `finalizing`. The host
settles all source effects, freezes one immutable bounded input, verifies the
actual journals and objects outside SQL, installs canonical index and manifest
files, and performs one exact SQL promotion to `sealed`. Repeated source polls
read persisted status. Frozen evidence cannot receive late source facts.

Audio playback wraps verified SDK segment bytes in a descriptor-derived WAV
header with the required RIFF pad. Gaps stay visible. The clinician opens
verified ECG segments on demand. Native review,
observations and delivery intents commit atomically. Mapping and HTTP delivery
happen afterward. An unavailable export destination does not erase native acceptance.

## Ownership and optional media

The root guard owns the OS lock, stream gates, exact control permits, writer and
verification resource admission, and bounded live ECG slots. The control pool
has four connections and the protected-effect pool has eight. Two ordinary
control scopes and three total scopes may hold permits; urgent work has its
own per-acquisition permit. An uncertain owner death does not return capacity.
Loss of the root lock, effective UID, trusted path or root identity stops the
writable service VM.

Run optional `mf_preview ~> 0.6.0` in a separate OS BEAM without capture
credentials. Exam uses independent bounded feed and signaling grants, exact
source slots and absolute request deadlines. Unknown HTTP cleanup quarantines the slot until actual retirement. A separate
root-owned authorization slot with uncertain database cleanup is not cleared by
optional-subtree restart; controlled host recovery may be required. Raw capture
and clinical review do not depend on Preview. Direct talkback has independent
cooperative renewal; signaling cannot forcibly stop established direct P2P media.

## Guides and qualification

- [Getting started](https://github.com/nshkrdotcom/med_fabric/blob/main/apps/exam/guides/getting_started.md): installed configuration and admission budgets.
- [Architecture](guides/architecture.md): pools, phases, freeze and promotion.
- [Browser to record](guides/browser_to_record.md): volatile capture, review and playback.
- [Handheld integration](guides/handheld_integration.md): exact v3 binding and durable flow.

Exam includes its three browser assets and has no Opus/RTC runtime requirement.
The shared Fabric wire schema and directional vectors are in
`apps/exam/test/fixtures` in the repository. Exam and Handheld each implement a
role-specific codec.

Release qualification requires formatting, compilation with warnings as errors,
unit and real PostgreSQL integration tests, strict Credo, Dialyzer, ExDoc,
installed-resource checks, browser/TLS/native faults and both complete native
soaks. The strict release runner refuses missing prerequisites. Source checks
alone do not qualify a deployment. See the [coordinated release guide](https://github.com/nshkrdotcom/med_fabric/blob/main/guides/releasing_exam.md)
for exact gates and retained evidence requirements.

**License:** [MIT](LICENSE).
