# Executable independent consumers

These executable consumers test package composition and private component
boundaries independently of the normal Exam application.

- [Six-package installed smoke](hex_smoke/README.md): exact release candidates,
  browser asset ownership, synthetic PLX and real Opus/RTP delivery.
- [Independent clinical core](clinical_core/README.md): explicit database
  handles, native decisions and outbox, FHIR mapping, actual delivery and
  exact reconciliation.

Neither consumer is a published package. Acquisition and qualification instructions are in
[the browser guide](../guides/browser_to_record.md),
[the native lab guide](../guides/handheld_demo.md) and
[release qualification](../guides/releasing_exam.md).

**License:** [MIT](../LICENSE).
