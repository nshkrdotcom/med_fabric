# 08 — FHIR delivery: one deadline, exact effect uncertainty

R21–R22, R03, R12, R27. Source `med_fabric/core/store/lib/mf_store/deliveries.ex`, `core/interop/lib/mf_interop/fhir_client.ex`, `apps/exam/lib/mf_exam/delivery_worker.ex`, SQL `outbox_deliveries`, `delivery_attempts`, `core/interop` mapping and qualification policy. Preserve existing pinned immutable FHIR representation, identifier/fingerprint, qualified conditional behavior and immutable attempt history. No broker or generic retry framework.

## 8.1 Why a lease is not a remote lock

`claim_delivery` writes lease_until and returns claim map without new lease field; `before_dispatch` appends possible_send and returns :ok. Existing lease 15s, Req receive_timeout 5s per read, connect/headers/body/GET not covered by total. A server may commit after local timeout, after worker death, even after lease expires. Lease fences local SQL completion only. `dispatch_allowed?` allows no previous attempts, all proven noncommitted, or qualified protected prior attempts; keep that strict. `confirmation_allowed?` requires noncommitted/matched/settled or qualified protected; no actual stage writer for settled. `reconcile` can discard matched when unqualified unknown, schedules bounded retries then unresolved next_due_at null. `remediate` can rearm status but does not settle ambiguity. No automatic second POST simply because GET empty or single exact remote match. Match alone may reflect a different writer or prior observation, or a still-running original request.

## 8.2 One budget from database clock to HTTP and projection

Retain one serial worker; due order next_due_at,id. Claim under existing encounter/outbox locks; `claim_delivery` returns exact lease/token/attempt. `before_dispatch` locks same row, verifies exact claim/lease/pinned bytes/qualification/history, then computes remaining DB ms **immediately before append** of possible_send. Require `remaining_ms >= min_send_ms + projection_margin_ms + admission_transit_margin_ms`; initial 1s + 2s + 0.5s, qualify. If too short, rollback `:lease_too_short` with claim-only history; expiry classifies noncommitted (no send row). Do not append possible_send merely to learn budget. Return remaining ms and pinned dispatch data from committed transaction. Monotonic sample immediately before call; subtract all elapsed including DB commit transit. No transport after local cutoff; require min_send_ms remaining. If no transport invoked, use existing recognized `{:noncommitted, :before_http}` only with exact single-use claim and positive local no-submission. No `:transport_not_started` atom. Projection margin is not guaranteed availability.

```elixir
with {:ok, claim} <- Deliveries.claim_delivery(db, id),
     start = System.monotonic_time(:millisecond),
     {:ok, %{remaining_ms: remaining} = dispatch} <-
       Deliveries.before_dispatch(db, claim, budget_policy()) do
  cutoff = start + remaining - projection_margin_ms()
  outcome = if cutoff - now_ms() >= min_send_ms() do
    FhirClient.dispatch(dispatch, cutoff)
  else
    {:noncommitted, :before_http}
  end
  Deliveries.record_attempt_outcome(db, claim, outcome)
end
# :lease_too_short => no possible_send; leave claim-only expiry to settle.
# Current record_attempt_outcome requires :sent; do not call it for claim-only.
# Never retry POST automatically.
```

The irreducible crash window between durable possible_send and actual HTTP invocation remains: a process can die before transport but after marker commit. History must conservatively remain unknown; no local transaction can atomically prove remote noncommit. Pre-budget guard removes needless markers, not this unavoidable gap. Lost marker response => no HTTP by this invocation; query history, do not replay same attempt. Lost projection response => read exact history. `require_claim!` checks token/attempt/lease under lock; expired late result cannot overwrite settled/newer claim. Existing `expire_claim` maps claim-only to noncommitted and possible_send to unknown. Reconciliation GET occurs outside SQL; when projecting compare exact expected attempt-history ordinal/fingerprint and status under lock, discard stale response on changed history, never overwrite later settlement/claim. DB wall clock jumps do not prove remote cancellation. POST+immediate GET share same cutoff; later GET-only reconciliation has own bounded budget. No HTTP inside tx. Distinguish positive pre-HTTP/qualified explicit noncommit from any post-submission ambiguity.

### Pinned Req/Finch adapter contract

Req 0.7.5, Finch 0.25.0, Mint 1.11.0 pinned. Existing Req retry:false, redirect:false, bounded body; preserve. Set fixed connect and pool checkout bounds compatible with lease (named bounded Finch pool with static transport timeout, not dynamically new `connect_options` per remaining millisecond generating many pools). `receive_timeout` <= remaining and maximum; Finch 0.25.0 exposes `request_timeout`, `pool_timeout`, `receive_timeout`; on HTTP/1 its request timeout is best-effort between socket reads and can overrun by a receive timeout. Configure all three (and fixed `connect_options: [timeout: ...]`), verify how Req 0.7.5 passes them to the actual adapter, and budget conservative overrun. Never treat `request_timeout` alone as a hard wall-clock guarantee. Enforce monotonic cutoff before POST and GET, on header/status handling and each `into` callback, including `bounded_body/2` accumulated <= current body cap. Check `now_ms` even on many small chunks. Propagate explicit aborted/deadline/oversize result as unknown after send, not noncommitted. Body and status handling bounded; no redirect or Req retry reset. Ensure timeout while no bytes arriving, slow headers, DNS/connect/TLS/pool wait; streaming callback only runs when data arrives, cannot by itself bound connection phase. Use tested pinned request timeout plus fixed connect/pool timeout; if adapter cannot guarantee total across all phases, a single monitored bounded transport task per serial poller with explicit cancellation and local teardown/reap proof; never start next unbounded task on timeout. Killing task not proof remote cancellation, retain possible_send unknown. If local transport cannot retire by grace, stop/restart affected service safely, no retry POST on unknown. Prefer native supported deadline API over task wrapper if proved. No new HTTP worker pool beyond bounded existing pattern.

```elixir
# Pseudocode shape; check exact Req options/into return types on pinned packages.
def request_with_deadline(opts, req_opts, cutoff) do
  left = cutoff - now_ms()
  if left <= 0, do: {:error, :deadline_before_transport}, else:
    run_bounded_req(opts, req_opts,
      receive_timeout: min(left, 5_000),
      pool_timeout: min(left, fixed_pool_budget()),
      request_timeout: left, # map to verified Finch option; best-effort alone
      into: fn event, acc ->
        if now_ms() >= cutoff, do: halt_body(acc, :deadline),
          else: bounded_body(event, acc)
      end,
      deadline: cutoff) # local wrapper contract, NOT a claimed Req option
end
```

Do not pass fictitious `deadline` option to Req. `run_bounded_req` is implementation responsibility to map verified adapter options and enforce cancellation. Use monotonic now function injected for pure budget tests; production timeout enforced externally even if callback never called. WP0 specifically exercises DNS stalls, TCP connect/TLS, header and read stalls, HTTP/1 best-effort overrun, pool wait and trickle body; prove cutoff plus local retirement does not permit overlapping dispatch. Test trickle body, delayed headers/connect, pool wait, GET after POST near deadline, deadline before transport, late response, process death, lease expiry and lost SQL projection. Actual remote test server records exact received requests/commits; assert no more than policy permits. Log safe codes not FHIR resource or remote IDs.

## 8.3 Proof-based resolution for unqualified destinations

Current code already protects against duplicate dispatch on unqualified unknown; do not weaken it to satisfy progress. Add explicit authenticated operator resolution of a specific attempt. Use existing immutable `delivery_attempts` with new allowed stage `settlement` outcome `settled` (or `noncommitted` only for positive remote noncommit proof). No new broker/table, no mutable history rewrite. Extend stage/outcome constraints and exact `attempts` aggregate; existing `attempts/2` uses `DISTINCT ON(attempt_id) ... ORDER BY attempt_id, ordinal DESC`; retain monotonic `ordinal` identity order and verify sequence restore. Enforce stage ordering `claim < send < result < settlement` (claim-only expiry may produce result without send) when appending; one settlement per attempt, unique exact idempotent retry and immutable proof reference. Review any later history and only allow if no incompatible subsequent send/claim active. Existing attempt table has `ordinal` identity, `evidence_ref` text, unique(delivery_id,attempt_id,stage) and immutable trigger; `settled` is already in outcome CHECK. Tighten stage/outcome pair constraints and add only missing structured settlement provenance fields (operator actor, proof digest/reference) or a canonical bounded settlement proof field, required iff stage settlement; preserve original rows and sequence. Record bounded trusted audit proof reference, actor, time and digest of verification evidence; no raw clinical payload or secret in logs. Existing operator `remediate` rearm remains safe GET-only on unknown. Resolution command available in non-listening or authorized operator workflow, role deliberately approved by clinical/interop owner (not every clinician). Do not accept an arbitrary user assertion that remote effect settled.

Proof policy D4: qualified conditional destination existing qualification_ref and protected attempts allow confirmation under existing exact match rules. Unqualified unknown requires authenticated remote audit evidence that identifies exact observation/identifier/destination, pinned resource content/fingerprint, exact dispatch or equivalent authoritative transaction resolution, and no outstanding late effect that can create another instance. For `settled` match verify exactly one correct remote resource and authoritative settled status, not merely GET matched. For noncommitted require positive remote evidence original send cannot commit later; absence/timeout insufficient. Proof adapter or authorized offline verification must be independently qualified for that destination. If proof unavailable, remain `unresolved`, due null after bounded reconciliation backoff, visible actionable reason/age, operator may rearm GET; no automatic second POST and no false confirmation. This is intentional safe block imposed by external authority, not permanent in-memory leak. If product requires all destinations eventual automated confirmation, require qualified conditional behavior or different verified remote contract; cannot manufacture proof locally.

```elixir
# External evidence verification outside SQL; authorized transition under lock.
def settle_attempt(db, id, attempt_id, actor, verified_proof) do
  locked(db, id, fn tx, d -> # existing encounter -> outbox locking order
    S.writable!(tx)
    authorize_settlement!(tx, actor, d)
    require_exact_pinned_proof!(d, attempt_id, verified_proof)
    case existing_settlement(tx, id, attempt_id) do
      row when not is_nil(row) -> exact_idempotent_result!(row, actor, verified_proof)
      nil ->
        require_not_dispatching!(d)
        history = require_terminal_result_and_original_claim!(tx, id, attempt_id)
        require_no_incompatible_later_effect!(tx, d, history)
        require_resolvable_outcome!(history, verified_proof)
        # NOT NULL token from ORIGINAL immutable claim, not d.claim_token
        append_settlement!(tx, d, history.claim.token, attempt_id, actor, verified_proof)
        case verified_proof.outcome do
          :matched -> confirm_if_all_attempts_proved!(tx, d, verified_proof.remote_ref)
          :noncommitted -> rearm_if_dispatch_allowed!(tx, d) # executions=0
        end
    end
  end)
end
```

Every mutating delivery path, including reconcile/remediate/expire, checks existing deployment writability under its transaction and exact lock/exclusion contract. Require original immutable claim and terminal `result` stage; if possible_send exists validate its exact same token and fingerprint. No new settlement while d.status dispatching or before target result is present; `record_attempt_outcome`/`expire_claim` must reject late results after settlement and stale token. Latest ordinal aggregate cannot revert settlement to unknown. Copy NOT NULL `delivery_attempts.token` from original claim; `persist_outcome` clears current outbox token. Require same attempt/stage order and no incompatible later sends or active claim; preserve confirmed delivery, no reopen. Idempotent exact same actor/proof digest/outcome returns canonical existing settlement/status without new append; different proof conflict, auth still mandatory. Existing uniqueness/immutable trigger prevents second stage. Reconciliation GET projection checks observed history version/ordinal under lock before any transition. No blind update based on stale remote match.

On verified noncommit, only if dispatch_allowed? across entire history AND no confirmed/matched incompatible observation or active later claim, set `status='retryable', executions=0, next_due_at=clock_timestamp()` atomically, claim/lease null. This re-arms exhausted 5-execution rows; if another unresolved unknown remains, stay unresolved/GET-only, preserve new proof. On trusted matched settlement confirm only when all attempts satisfy existing confirmation predicate and proof establishes exact remote identity, no latent incompatible send; otherwise retain settled stage and unresolved reason. Never accept request body's arbitrary verified flag. Preserve clinical immutable observation, mapping version, original claim token/ordinal/proof provenance in backup inventory. Explicit status pending/retryable/dispatching/unresolved/confirmed, matched_but_unproved reason, authorized operator path. Existing [5,30,120,600,1800] backoff, exhausted due null visible, no automatic unqualified replay or fictional settlement. Exact proof and D4 required.

## 8.4 Release conditions

Run pinned conditional and unqualified server fixtures; one unqualified lost reply must never produce a second POST unless positive noncommit proof, exact GET alone remains unresolved, trusted settlement transitions to confirmed with immutable new stage. Simulate remote late commit after local kill/lease expiry, multiple matches, wrong resource, missing resource, proof from other destination/attempt, forged proof, concurrent operator/worker, lost settlement commit reply, restore of unknown history. Qualified path only dispatches protected conditional operation and verifies qualification reference; no weaker fallback. Prove bounded local deadline and teardown independently of remote effect. No new HTTP behavior released without destination qualification and D4 sign-off.
