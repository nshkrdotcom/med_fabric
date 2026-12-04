# Private clinical core and explicit hosts

Domain, Store and Interop are private components of `mf_exam`, also exercised
by an independent, unpublished fixture host. Their interfaces take an explicit
database, transaction or destination rather than depend on a globally named
Exam pool or user interface.

MedEx supplies technical evidence contracts; clinical eligibility belongs to Domain. Domain accepts verified native evidence and explicit actor/time. It validates
choice, contiguous sample selections/epoch, acknowledged defects, eligible events
and exact native decimal values. Selected values are nonnegative; only SpO2 has
the supported lab upper bound 100. Zero is permitted and pulse above 100 is not
rejected solely by that limit. These are supported native validation rules, not diagnostic thresholds. Preserve raw SFLOAT bits, special indicators,
status and time provenance. Neither binary floating-point reinterpretation nor an extra clinical threshold
is part of this validation.

Store accepts one native plan atomically. The stable client request key is scoped
to encounter and authenticated actor; canonical request content excludes newly
generated commit time. Exact committed replay is an authorized read even after
closure. Changed content or competing decisions conflict. A repeat allocates one
new child acquisition, and replay returns the same child. Manual evidence uses
an explicit immutable row; SQL enforces XOR/composite encounter/source references.

Valid export-intended observations get one stable intent each even without export
configuration. FHIR mapping happens only afterward. The external identifier
system is `urn:uuid:<deployment UUID>`, with stable native observation ID as value.
Store persists pins and attempt state; Interop performs no clinical mutation.
There is no alternative acceptance route or synthesized waveform observation.
