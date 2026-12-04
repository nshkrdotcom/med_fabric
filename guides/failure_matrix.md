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

## Revision-4 effect and maintenance interleavings

| Fault or boundary | Required behavior and focused regression |
| --- | --- |
| ECG current-chunk fsync paused after admission | Heartbeat endpoint, sibling audio ACK and independent acquisition control complete before release; `effect_isolation_test.exs` |
| Projection races settlement | Acquisition UPDATE precedes attempt UPDATE in both sessions; observer sees projection blocked on the acquisition while settlement obtains attempt NOWAIT; `effect_lock_order_test.exs` |
| Completed heartbeat rollback is SQLSTATE 55P03 | Retry only the failed phase once in its original budget; successful renewal is not repeated after poll failure; `control_retry_test.exs` |
| Normal old ingress DOWN during takeover | Wake the monitor, retain the original deadline and reconcile poisoned custody before one readmission attempt; root gate policy tests |
| Caller disappears while takeover waits | Poison the incumbent/opening; a late response cannot reactivate the old connection |
| Warm prefix file stamp or root incarnation changes | Discard the cached proof and perform bounded cold verification |
| Highest chunk contains only a valid rollover preamble | Return the exact prior-chunk receipt, with no progress credited to the empty chunk |
| Empty first chunk or preamble-only first chunk | Retain as an unpublished preparation until SQL accounting and quiescence are positively proved |
| Disconnected stream has a non-null SQL receipt | Pin its complete predecessor chain before any reconnect |
| Restored older SQL beside newer chunks | Refuse namespace reconciliation and preserve newer bytes for investigation |
| Cleanup VM dies after an unlink | All pinned bytes remain; a fresh root owner reconciles and completes the receiptless cleanup idempotently |

The source-barrier tests report original and instrumented source/BEAM identities.
The external cleanup test terminates a real VM at the actual unlink boundary;
it is a process-crash test, not a power-loss durability claim. Native installed
qualification and both clean soaks remain separate required evidence.
