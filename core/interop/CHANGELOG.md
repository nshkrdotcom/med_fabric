# Interop changelog

## 0.6.0 - 2026-12-05 (incomplete candidate)

- Align candidate versions and dependencies; see the root reliability ledger for actual changes.
- Release blocked; no BEAM or installed qualification evidence.

## 0.5.0 - 2026-12-03

- Align this private source component with Exam 0.5.0; it remains unpublished.
- Preserve clinical and revision-3 SQL/FHIR semantics. Store admission and
  deadline changes are qualified through the actual Exam and private-core paths.
- Separate destination validation from transport execution. An exception after
  transport invocation cannot prove that a remote write did not happen.

## 0.4.0 - 2026-11-30

Retain explicit host ownership and independently pinned native-to-FHIR mapping
and delivery in the Exam 0.4.0 composition. Representation or network failures
remain delivery outcomes; they do not invalidate committed native acceptance.

This is a private component version, not a separately published package.

## 0.2.0 - 2026-11-26

Map validated native observations after acceptance. Pin exact FHIR identifiers,
references, resource bytes and mapping version; distinguish possible remote
effects, conflicting/multiple matches and exact clinical readback. Remove WAV
provenance and the duplicate unchecked device observation mapper.

This component remains private; it is included only in the `mf_exam` 0.3.0
monolith and is not a separately published package. Native qualification pending.

# Healthcare record exchange changelog

## 0.1.0

- Implemented `MedFabric.Interop.FhirClient` to map reviewed recording digests
  and manually entered pulse rates to HL7 FHIR R4 `Observation` resources with
  conditional create (`If-None-Exist`) and strict typed read-back confirmation.
