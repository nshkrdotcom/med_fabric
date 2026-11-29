# Med Fabric Exam

`mf_exam` **0.4.0** is the Phoenix/LiveView host for Fabric acquisition v3,
verified waveform and measurement evidence, native clinical acceptance and
independently durable FHIR delivery. It composes the private Domain, Store and
Interop components into one Weld application.

```elixir
def deps, do: [{:mf_exam, "~> 0.4.0"}]
```

Exam requires Elixir `~> 1.20`, the qualified OTP toolchain, PostgreSQL,
`med_ex ~> 0.5.0`, an immutable deployment UUID and a dedicated service-owned
artifact root. Only the fresh revision-3 SQL/artifact namespace is supported.
Startup refuses an incompatible schema, deployment identity or unexplained
artifact inventory. It performs no destructive reset or migration.

## Acquisition and evidence

| Source | Authority and evidence |
| --- | --- |
| Paired Handheld | Enrolled device and clinician grant; native audio and ECG |
| Browser microphone | Patient session and server-created acquisition; volatile page-local PCM |
| PLX spot check | Canonical measurement events and exact collection inventory |
| Manual pulse | Native immutable manual evidence, then a separate review decision |

The host stages validated frames without SQL or filesystem work. A protected
checkpoint authorizes one exact group, applies one original admission deadline,
and waits for its bounded result while retaining authority locks. Only the
nine-field durable receipt can acknowledge source evidence. A stream terminal
records that same receipt plus its disposition; final index verification occurs
later in a bounded worker.

Finishing an acquisition returns `settlement_pending` or `finalizing`. The host
settles all source effects, freezes one immutable bounded input, verifies the
actual journals and objects outside SQL, installs canonical index and manifest
files, and performs one exact SQL promotion to `sealed`. Repeated source polls
read persisted status. Frozen evidence cannot receive late source facts.

Playback uses generic verified SDK reads and a descriptor-derived WAV header
and required RIFF pad. No gap is filled with invented samples. Native review,
observations and delivery intents commit atomically; mapping and HTTP happen
afterward. An unavailable export destination does not erase native acceptance.

## Ownership and optional media

The root guard owns the OS lock, stream gates, exact control permits, writer and
verification resource admission, and bounded live ECG slots. The control pool
has four connections and the protected-effect pool has eight. Two ordinary
control scopes and three total scopes may hold permits; urgent work has its
own per-acquisition permit. An uncertain owner death does not return capacity.
Loss of the root lock, effective UID, trusted path or root identity stops the
writable service VM.

Optional `mf_preview ~> 0.4.0` runs in a separate process without capture
credentials. Exam uses independent bounded feed and signaling grants, exact
source slots and absolute request deadlines. Unknown HTTP cleanup quarantines
the slot until the optional subtree and pools restart. Diagnostic evidence does
not depend on Preview. Direct talkback has independent cooperative renewal.

## Guides and qualification

- [Getting started](guides/getting_started.md): installed configuration and admission budgets.
- [Architecture](guides/architecture.md): pools, phases, freeze and promotion.
- [Browser to record](guides/browser_to_record.md): volatile capture, review and playback.
- [Handheld integration](guides/handheld_integration.md): exact v3 binding and durable flow.

The package includes its three browser assets and has no Opus/RTC runtime
requirement. The shared Fabric wire schema and directional vectors live in the
repository's `build_support` directory; each role has a small explicit codec.

Release qualification requires formatting, compilation with warnings as errors,
unit and real PostgreSQL integration tests, strict Credo, Dialyzer, ExDoc,
installed-resource checks, browser/TLS/native faults and both complete native
soaks. The strict release runner refuses missing prerequisites. Source checks
alone do not qualify a deployment. See the repository release guide and the
revision-4 implementation handoff for the exact run ledger.

**License:** [MIT](LICENSE).
