# Failure and recovery matrix

Use this matrix to decide whether to retain source data, retire an owner,
reconcile durable state or block further writes when an operation fails.
A missing acknowledgment is not proof that the underlying effect failed.

| Fault or boundary | Required current behavior |
|---|---|
| Source batch is not proven locally durable | Do not send it as persisted source; retain uncertain files for reconciliation |
| Writer returns `Staged` | Retain source and credit; no durable acknowledgment |
| Fresh frame is refused at the transport boundary | Close the whole binding, confirm D, replay only missing retained operations |
| Empty checkpoint or discard | No filesystem effect; never mint journal progress |
| Admission cutoff expires before writer admission | Known refusal without the requested effect |
| Wait expires after submission | Unknown result; retire and prove actual OS/resource quiescence |
| Known DB backend loss before submission | Do not submit; retain the gate until cleanup is proved |
| Revoke after one exact locked authorization | That one group may enter before its original cutoff; no new authorization |
| Effect pool or ordinary permit saturation | Fail busy before queue/checkout; preserve reserved control capacity |
| Ordinary owner or connection disappears | Retain its root permit until actual connection/transaction cleanup |
| ACK arrives on an old binding | Ignore it; it cannot renew authority or reclaim source |
| Persisted ACK followed by deletion crash | Verify the witness, reclaim covered whole batch files idempotently |
| Batch straddles confirmed D | Keep the file and replay only its uncovered suffix |
| Produced witness exceeds local tail | Report exact known loss separately from an unobserved tail |
| Journal/object/index corruption or rollback below known receipt | Block; never guess a truncate or repair |
| Live recovered prefix | No terminal index and no claim of completed evidence |
| Durable terminal without index | Independently verify after quiescence, then install exact index |
| Prepared successor without identity record | Preserve known reserved preparation; no evidence or source ACK |
| Failure before frozen snapshot | Remain `settlement_pending` or blocked; no `finalizing` without a snapshot |
| Failure after freeze or manifest installation | Reuse the exact immutable snapshot; one compare-and-promote |
| Unpromoted content-addressed manifest | Verify against the frozen input; it is not visible clinical evidence |
| Budget exhaustion | Preserve prefix and closure reserve; explicit capacity block, no fake closure |
| Browser page/context loss | Finite buffers, exact known gaps or unknown tail; no offline continuity claim |
| Native clinical choice invalid | Abort the whole plan; no partial observations or delivery intents |
| Valid native choice, unavailable mapper/network | Keep acceptance and an independent blocked/unresolved intent |
| Lost HTTP reply or stale sender | Preserve pinned identity and uncertainty; distinct retry/confirmation rules |
| Preview/native/HTTP cleanup uncertain | Retain or quarantine occupied capacity until actual cleanup |
| Root lock, deployment UUID or catalog mismatch | Refuse writable service and preserve evidence |

The native runners execute actual installed process/network/database/native
faults. Precise internal boundary cases use `ops/handheld/fault_build.exs`, a
separately identified test build compiled in memory before application startup.
It records original source and instrumented BEAM hashes; its results are labelled
as instrumented. No production application reads a fault selector or barrier
environment setting. Both clean long soaks use the unchanged installed candidate.

Process kill, a return-value mock and bounded model checking prove different
properties. None establishes physical power-loss durability. Retain exact command,
status, source/archive identity, fault point and post-fault durable observation.
