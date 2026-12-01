# Independent clinical core host

This private test consumer exercises Domain, Store and Interop without the
Exam application. With two explicit database handles, it records manual
evidence, commits native review, observations and outbox intents atomically,
checks authorized replay after closure, then maps and dispatches FHIR resources
and reconciles exact remote outcomes. It is not a public release package. No Exam application, routes, sockets, process names,
recording root or peripheral participates.

Set `MF_CORE_DATABASE_URL_A`, `MF_CORE_DATABASE_URL_B`, two distinct stable
`MF_CORE_DEPLOYMENT_UUID_A` / `MF_CORE_DEPLOYMENT_UUID_B`, `MF_CORE_FHIR_URL`,
`MF_CORE_PATIENT_REF` and `MF_CORE_ENCOUNTER_REF` to dedicated synthetic services.
Both databases must be empty or already have the exact supported revision-3
schema and corresponding deployment identity. No command resets either database.
The referenced Patient and Encounter must already exist in the test FHIR service.

Run from the repository root:

```sh
ops/qualify_core_host.sh
```

The runner assembles an independent directory containing the three private core
components and this consumer, resolves the bounded `med_ex ~> 0.5.0` dependency,
compiles without warnings and runs the tests. Its environment can select the
signed candidate registry during qualification. Preserve the generated lock,
dependency tree, stdout, versions and registry/archive checksums as evidence.
The copied consumer has no runtime checkout-relative access to Exam. The script
retains its evidence directory and never publishes a package.

The Database B case checks that an unavailable external reference
representation blocks export after native acceptance. A separate case rejects
a negative pulse as invalid native evidence. The broader integration suite additionally tests
multi-metric atomicity, unsupported mapping, concurrency, lost responses and
both safe retry/confirmation predicates. This fixture makes one first dispatch;
it does not assert conditional-create qualification for an arbitrary server.

**License:** [MIT](../../LICENSE).
