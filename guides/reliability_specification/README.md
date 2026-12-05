# MedEx / MedFabric — reliability engineering specification

**Status:** greenfield implementation specification for staff review; selected design directions, not clinical release approval or executed qualification. There are no installed users or production data to preserve; the only supported initial deployment is a clean, empty baseline.

**Objective:** preserve acknowledged evidence, prevent incorrect clinical or physical effects, and continue or recover after faults without accumulating permanent in-memory barriers. Work within the existing Elixir/OTP, PostgreSQL, filesystem journal and isolated Preview architecture. Simplicity is a safety property: remove unnecessary mechanisms, retain mechanisms that enforce proven invariants, and add only the minimum state needed to resolve a concrete failure.

## Read in order

| Document | Purpose |
|---|---|
| [01-assurance-contract.md](01-assurance-contract.md) | Failure model, invariants, priorities, selected design baseline and decisions |
| [02-findings.md](02-findings.md) | Source-grounded register; severity, failure sequences, corrective action and evidence required |
| [03-store-and-schema.md](03-store-and-schema.md) | SQL durability, pool and transaction redesign, direct schema and concurrency contracts |
| [04-root-custody-and-otp.md](04-root-custody-and-otp.md) | Root ownership, bounded custody, ingress and supervision implementation |
| [05-recovery-and-settlement.md](05-recovery-and-settlement.md) | Atomic expiry, fair settlement, bounded exact recovery, backup inventory and reclamation |
| [06-handheld-and-clinical-identity.md](06-handheld-and-clinical-identity.md) | Durable preparation, OS continuation, browser limits, review/manual/command identities |
| [07-sdk-and-preview.md](07-sdk-and-preview.md) | Native/file durability, precise checks, canonical bounds, disposable preview |
| [08-delivery.md](08-delivery.md) | One HTTP deadline, immutable attempt history, qualified and unqualified reconciliation |
| [09-verification.md](09-verification.md) | Fault injection matrix, oracle design, qualification evidence |
| [10-operations-and-deployment.md](10-operations-and-deployment.md) | Installed service operation, backup/restore, clean initial deployment, recovery runbooks |
| [11-project-plan.md](11-project-plan.md) | Every Mix root, implementation ordering, traceability, approval criteria |
| [12-source-inventory.md](12-source-inventory.md) | Snapshot fingerprints and path inventory |
| [13-references-and-review-limits.md](13-references-and-review-limits.md) | Scope, dependencies, unresolved evidence and sign-offs |
| [14-integration-contracts.md](14-integration-contracts.md) | Full-source cross-boundary anchors, exact API contracts and failure walkthroughs |
| [15-decision-and-proof-checklist.md](15-decision-and-proof-checklist.md) | Consolidated design decisions, acceptance and proof obligations, source-specific checks and ownership |

## Non-negotiable disposition

* Retain the physical-to-SQL acknowledgement sequence, immutable clinical evidence, single review per evidence, exact journal and predecessor verification, fail-closed startup and disposable preview boundary.
* Delete SQL permit shadow-locking, not physical custody. Isolate ordinary and urgent transactions by pool; PostgreSQL remains the sole SQL lock/transaction authority.
* Make confirmed pre-effect refusals and explicit safe completion release resources. If actual physical retirement is proved but outcome unknown, retain only the affected stream gate for exact cold reconciliation; otherwise stop the OS service domain. Rebuild root runtime epoch after critical dependency restart, not only root restart. Keep recovery-before-listening; isolate independent runtime siblings under one_for_one, pair settlement task/scheduler lifetime under one_for_all, and forbid runtime-parent same-epoch rebind. Open configured encounters only after cold proof and run normalization. Never assume a DOWN message proves an OS effect stopped.
* Keep expiry SQL-only and finalization the sole quiesce/freeze/verify owner. Persist a pre-work run token and 15s/60s interrupted retry backoff before launching physical finalization; separate due from actual work deadline and park the third interrupted run explicitly so healthy work proceeds. Use the reserved closure budget for clinician stop; an integrity block cannot clear another live run. Remove duplicate physical maintenance from expiry.
* Replace whole-deployment materialization with bounded, exact verification. Keep exact namespace, nonsealed recovery, predecessor pinning, authority comparison and full offline restore proof. Chunk-level sealed layout and anchored terminal proof for eligible single-fence streams, full fold for unanchored retained receipts, plus full on-use and bounded scrub is the selected startup proof scope (S1), with explicit interior record/payload detection-latency and mixed-history RTO acceptance gates.
* Preserve one durable Handheld identity before network admission. Use one service-level cold restart owner, not overlapping restart coordinators. Browser remains interruptible in this baseline.
* Resolve lost replies with the existing durable identity or a narrow missing identity. Do not add a generic client intent service or browser spool.
* Outbound unknown effects remain unknown until proof; a deadline, an empty remote query or a dead worker is not proof of noncommit.

This package is an implementation specification and review baseline. Code fragments are deliberately labeled skeletons; the actual pinned libraries and full fault lanes must be exercised before releasing. Edit the single schema, spool format, JS and public interfaces directly. No version-to-version data transformation, backfills, compatibility readers, parallel writers, rollout flags or speculative redundancy layers. Day-two crash recovery, exact backup/restore and preservation of all data created after first use remain mandatory.
