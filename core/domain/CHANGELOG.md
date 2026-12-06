# Domain changelog

## [0.6.1] - 2026-12-06

- Align the private component with the coordinated 0.6.1 package identities.
- Local source and installed qualification remain pending.

## [0.6.0] - 2026-12-05

- Align private source component with `mf_exam` 0.6.0 and `med_ex ~> 0.7.0`.
- Preserve pure clinical review eligibility, uint64 counter validation, and
  atomic multi-metric decision semantics with zero runtime I/O.

## 0.5.0 - 2026-12-03

- Align this private source component with Exam 0.5.0; it remains unpublished.
- Preserve clinical and revision-3 SQL/FHIR semantics. Store admission and
  deadline changes are qualified through the actual Exam and private-core paths.

## 0.4.0 - 2026-11-30

Bind native evidence and review plans to the MedEx 0.5.0 typed contracts in
Exam 0.4.0. Preserve pure eligibility and decision semantics, including atomic
validation of multi-metric selections.

This is a private component version, not a separately published package.

## 0.2.0 - 2026-11-26

Add pure native review plans, exact decimal eligibility and explicit manual
evidence provenance. Remove continuous-WAV evidence and move clinical selection,
range/defect validation and stable observation identity into Domain. No external
FHIR mapping or database access participates in native validation.

This component remains private; it is included only in the `mf_exam` 0.3.0
monolith and is not a separately published package. Native qualification pending.

# Pure encounter decisions changelog

## 0.1.0

- Implemented `MedFabric.Domain.Evidence` constructors for validated 48 kHz mono
  PCM16LE recording artifacts and manually entered pulse-rate measurements.
