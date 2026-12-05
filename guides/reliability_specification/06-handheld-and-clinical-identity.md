# 06 — Handheld continuation and clinical request identity

R14–R18, R19, R24, R29. Source: `med_fabric/apps/handheld/lib/mf_handheld/{session,paired,spool,transport,device_control,monitor,plx_adapter}.ex`, `spool/{metadata,batch,plan}.ex`; `apps/exam/lib/mf_exam.ex`, `mf_exam_web/{router,acquisition_socket,browser_stream_socket,device_socket,exam_live,device_live,device_action}.ex`; `priv/static/{exam,acquisition}.js`; Store `records`, `device_commands`, `acquisition_sessions` and SQL schema. Browser remains distinct from durable Handheld.

## 6.1 Handheld: exclusive lock, prepared identity, then hello

`Session.run` reads/mints identity and computes `Paired.sources` then `preflight`/`initial_admission` before resources and Spool root. `load_identity` checks 7 fields including boot and origin_us; `execute` writes identity later; first hello already admits boot and descriptors. Two contenders can read absent identity and mint different boots; process crash after remote admitted before disk identity lost. `Paired.sources` deterministic from boot, acquisition/device, seed/variant and config, not `origin_us`; preserve same descriptor reference. Current `execute` fresh branch rewrites origin_us just before source start; do not tie descriptor to newly chosen clock origin accidentally. Spool lock uses current `session_root` process and guardian; one root only, no second acquisition inside execute. All identity/source marker reads (including frozen `final_inventory`) under lock. Durable identity preparation may create root/identity only, not active queues, monitor, source_started marker or production. Validate config first without reading mutable root, create root safely, acquire Spool root/guardian, validate identity/marker under lock, persist prepared identity before first network message. Exact config semantics (acquisition, device, encounter, profile, boot, api revision, seed/variant/duration/descriptor hash as applicable) must be bound to the durable identity: current 7 fields omit some source config; require a canonical descriptor/config fingerprint, not a second identity record. Do not store transport credential secrets in durable identity; verify current authenticated binding externally. Separate prepared identity (stable for entire acquisition) and source-start witness (clock origin/producer marker). Use exactly one new immutable `identity.json` and a separate immutable `source_started.json`; update all readers and tests directly. No alternate metadata layout or conversion branch. Frozen phase never starts or modifies source/queue evidence.

```elixir
# Proposed Session.run structure; use existing resources/Spool APIs, no second runner.
def run(config, profile) do
  :ok = validate_config(config)
  root = root_for(config)
  {:ok, resources} = start_resource_supervisor()
  hub = new_session_hub()
  try do
    {:ok, spool_root} = start_exclusive_root(resources, root) # one guardian
    {:ok, identity} = load_or_prepare_locked(spool_root, config, profile)
    sources = descriptors(identity)
    :ok = verify_prepared_descriptor_identity(identity, sources)
    :ok = preflight(identity, sources)
    admission = initial_admission(identity, sources)
    execute_locked(identity, admission, sources, spool_root, resources, hub)
  after
    retire_all_resources_or_halt(resources)
    delete_hub(hub)
  end
end
```

`load_or_prepare_locked`: absent identity + no marker/record/seal/ack/queue => create stable boot and canonical prepared metadata with checked close, file sync and dir sync; if any source artifact present without identity => explicit integrity failure (never mint replacement). Existing identity => verify exact expected immutable config and marker; no rewrite boot/descriptor. If fresh clock origin needed, persist exact source-start witness including origin_us before producer dispatch; if power loss between witness and start, conservatively mark unknown tail/interrupt even if no production (do not pretend not started). If marker absent and only prepared identity/no records, reconnect same boot and allow initial producer only after authorized capturing and durable source witness. If marker exists, never start actual producer again for same acquisition on cold invocation; `Paired.interrupt_after_restart` uses durable prefix and known production witness to represent exact known gap or unknown tail; PLX read final inventory/seal, preserve existing recorded events and marker semantics, don't collect new measurement because of a restart. If no device replay qualification, new source is a linked clinical acquisition, not resumed original. `Monitor` state/command history and `source_finished` records remain durable and exact; no reset of control epoch on retry. Verify exact saved bytes/descriptor, file and directory durability. No ACK/reclamation before downstream exact proof. Preserve `Session.admission_plan` frozen phases (settlement_pending, finalizing, sealed, verification_blocked, integrity_blocked), read-only `final_inventory` checks seal vs inventory and rejects conflict; no queue activation/reclamation, no capture authority claimed. If a prepared root receives frozen remote phase but has no required final inventory, fail explicit missing final inventory, do not invent empty event list. Frozen paired empty inventory semantics retained only as current protocol permits. 

**Direct metadata contract.** `identity.json` canonical bounded object contains acquisition_id, device_id, encounter_id, profile, boot, api_revision, descriptor/config fingerprint (and the exact nonsecret canonical source config necessary to reconstruct descriptors if not already present in invocation); use a single field spelling across Session/Spool/Paired. Bind seed/variant, duration and every source-affecting setting discovered in WP0, including producer protocol, rates and descriptor parameters. Exclude transport secrets; validate current authenticated binding separately. `source_started.json` is a separate immutable canonical object with origin_us and producer-start witness bound to prepared boot/identity digest. It is synced before dispatch; its existence means source may have started, not proof of how many samples were produced. `origin_us` is never part of prepared descriptor identity. Require exact key set, bounded parser, immutable install, reject wrong config/boot or contradictory marker. A fresh empty root can be initialized; subsequent restarts must match the exact prepared format and never fabricate missing identity or overwrite acknowledged evidence. No parser for an alternate seven-field layout. T66–71,T188–189.

Network lost hello: same prepared identity used on restart, authentic host checks boot/descriptor binding and generation; query actual phase, not local assumption. Existing bounded reconnect, heartbeat, producer authorization cutoff remain. Do not extend local authority merely because connection retry succeeded; authenticated reply and exact generation needed. Source must stop at authority deadline even when offline; known source-produced tail after final durable prefix may be represented by existing gap/terminal facts, unknown physical samples remain unknown. Local spool `P` vs `L` vs host `D` must remain separate. `Transport` reconnect never replays command to device blindly; poll exact command identity/readback.

## 6.2 One restart owner, not a session coordinator

Current Handheld application starts Task.Supervisor, `Session.run` creates resource supervisor max_restarts 0 and may `System.halt(1)` on unproved cleanup. Retain single invocation runner and bounded in-invocation network retry. Use systemd/service manager for BEAM/OS cold restart exact same configured acquisition, spool path and immutable source config; cannot launch new boot because old durable identity exists. Unit uses control-group kill, no root sharing. Exit semantics: 0 only when known terminal (completed or explicitly durably interrupted with final host disposition / no more work needed); retryable transient/unresolved custody exits nonzero restart, bounded rate/backoff; known permanent identity/integrity contradiction or invalid configuration exit explicit non-restart code (e.g. 78) plus health alarm. If interrupted locally but final delivery/settlement outstanding, not terminal success until evidence is durably staged and required handoff outcome confirmed or explicit operator blocked. Do not restart forever on sealed known interruption or configuration mismatch. Do not treat ordinary source interruption as clinical success. `System.halt` on lost custody retains durable data and OS lock process teardown; no new invocation until old cgroup gone and root acquired; kernel stuck case stays blocked. Runbook in 10. If host unreachable indefinitely, durable spool retained and bounded stop/resume; service manager rate limit alert, no silent data deletion.

Test crash before root lock, between lock and prepare, after prepare sync/before hello, hello committed/lost reply, after hello/before source witness, after witness/before producer, after frame sync, after local ACK metadata sync/before unlink, frozen admission, concurrent invocation, source config mismatch. Assert exact one boot and no duplicate production for started root. Reference synthetic devices are not evidence real device replay works; qualify actual RDP1/PLX peripheral and hardware timing separately.

## 6.3 Browser: interrupted local source, durable server status

Browser `acquisition.js` stores page/boot/pending credit buffer in memory and docs distinguish volatile browser capture from durable Handheld spool. Do not build IndexedDB/Web Locks or pretend browser renderer/page lifecycle can guarantee power-loss durable production. UI on reload/disconnect explicitly identifies previous reserved/capturing/settling acquisition for encounter and actor, committed prefix/final status and unknown unsent tail, no silent replacement. Existing `create_browser` idempotency keyed by encounter/actor/request_id with browser_session/page binding and secret is correct for same-page lost replies; retain exact same request and binding while page lives. Reload is new page, cannot use old authority secretly. Provide authorized list/status of own active/reserved acquisition, without exposing credentials, via existing controller/LiveView query (no separate intent subsystem). If old page still active, avoid duplicate acquisition; explicit stop/expiry and finalizer before new acquisition. If no row found after known failure, user may explicitly start new capture; absence of current connection not absence of SQL committed creation. If an operation legitimately supports status by opaque create request, retain only opaque key in sessionStorage until lookup, not payload, not secret, not automatic restart. If key absent, list by authorized scope. Browser stream socket ACKs only exact projected receipts, preserve credit and terminal handling. Distinguish no_evidence unadmitted expiry vs interrupted evidence. Clinical owner D2 signs label and workflow; separate design if offline continuity demanded.

## 6.4 Clinical review and manual evidence

`Records.accept_plan` verifies source and rejects second review via `verify_source!`; SQL uniqueness constraints and immutable triggers plus review/observations/outbox atomic transaction guarantee single review per source. Do NOT permit multiple decisions on same source or add client-side review queue. Existing request id exact replay stays. For lost response/reload, authorized `review_for_source(db, enc, actor/session, source_id, expected_source_digest)` lookup existing review and observations/delivery status using existing immutable rows; authorization same as clinical read, don't expose unauthorized evidence. `accept_plan` when existing review found, compare canonical logical choice/plan/source and actor policy; identical logical choice returns canonical stored result (no new review, observations, outbox); different choice returns explicit conflict and shows actual committed review, not pretend success. If original reviewer differs, enforce clinical read permission and display actor; do not let another actor impersonate original request. If no committed review, proceed existing transaction/constraints; unique race loser queries authoritative row and compares. `exam_live`, `device_live`, `exam.js` render current review on reconnect/reload, disable duplicate submission once status known. No localStorage of pending clinical review, no new review-intent endpoint. Clinical correction/repeat separate explicit linked workflow if allowed, not edit immutable record.

`Records.put_manual/5` already idempotent on ID and exact evidence. `MedFabric.Exam.pulse` generates fresh identity/time each call. Lost reply followed by new ID creates second *manual evidence*, not second review of same source. Add narrow stable client request key at actual manual submit caller; derive the existing global evidence ID from the canonical domain-separated tuple (03); no new column or raw globally scoped client ID. The input fingerprint must be stable across retries; server-generated `DateTime.utc_now()` effective_at cannot be compared against a regenerated time. Choose server time on first insertion once, under lock; on retry find existing ID before constructing time, compare actor/encounter/value/unit/type and any explicit user-specified effective_at. If same logical intent, return canonical evidence with original time; if changed payload same key conflict. Different intentional measurement gets new key. Only opaque key stored across reload (sessionStorage if browser needs it); no PHI in browser persistent queue; authoritative lookup status by key/scope or existing list. UI should not auto-resubmit after reload without user action; show existing evidence. Apply this pattern only to actual missing manual identity, not all Store writes.

```elixir
# Skeleton inside ordinary transaction with encounter lock and auth.
id = Serialization.sha256(CanonicalJSON.encode(
  ["medfabric.manual.v3", enc, authenticated_actor_id(actor), request_id]))
case manual_by_id(tx, id) do
  nil ->
    evidence = build_pulse(value, effective_time_once(tx), actor)
    insert_manual!(tx, id, evidence)
  existing ->
    if same_logical_manual_intent?(existing, value, actor, enc),
      do: existing,
      else: S.abort(tx, :manual_request_conflict)
end
```

Preserve domain pure `Evidence` and `Review` validation: clock and nonce generated at host/Store boundary, not pure core. Authenticated stable key is not authorization. Tests commit reply loss, reload, same/different choice, manual effective_at regeneration, concurrent same key/different value, unauthorized status. Never log evidence values.

## 6.5 Device command identity and unknown interlock

`DeviceCommands.request/5` mints nonce per call, derives current epoch/watermarks and `fingerprint`; REST DeviceAction and LiveView event may submit twice after timeout. Add request/6 `(db, enc, id, actor, gain, request_id)` with unique `(acquisition_id,request_id)` and immutable logical comparison actor,target/op,gain. On retry acquire existing encounter SHARE → acquisition/session UPDATE snapshot locks before lookup, then look up exact command before deriving new epoch/watermarks or requiring still capturing for a replay read; authorization still required to read this acquisition/command; new mutation requires current authority. Return existing command id, fingerprint, state/outcome (including unknown), no new send. Same-acquisition concurrent requests serialize before lookup, so both exact retries return the same row; unexpected unique violation is an invariant error (not a busy retry); exact same key different intent conflict. Keep `MedEx.ControlInterlock`, existing durable `DeviceControl` applied/readback history and boot/generation/watermark checks. Distinguish raw command result counters numeric domains: receipt durable_sample use `::text` + bounded uint64 parse, not bigint; epoch/generation signed or uint64 according to actual contract, no hidden cast. Update UI/transport JSON decimal strings, no JS Number for counters.

```elixir
def request(db, enc, id, actor, gain, request_id) do
  Postgres.write(db, fn tx ->
    s = S.snapshot!(tx, id, :update) # encounter SHARE, acquisition/session UPDATE
    authorize_command_status!(tx, s, enc, id, actor)
    case command_by_request(tx, id, request_id) do
      nil ->
        authorize_request!(tx, s, enc, id, actor)
        ensure_no_unresolved_target_effect!(tx, id, "handheld_monitor")
        insert_new_command!(tx, s, actor, gain, request_id) # existing pure interlock
      existing ->
        if same_logical_command?(existing, enc, actor, "handheld_monitor", gain), do: existing,
          else: S.abort(tx, :command_request_conflict)
    end
  end)
end
```

`poll` currently selects earliest requested/dispatching/outcome_unknown ordered updated_at, readback_command may return base after `readback_count` budget, leaving old unknown blocking later rows without explicit state. Do not simply skip unknown to deliver later gain command: prior physical effect may have applied and epoch uncertain. Define interlock for same target: while unknown/dispatching, no second new command admitted for that target (existing previously requested entries need explicit not-dispatched rejection or held status; do not silently apply out of order). Readback retries bounded and due-aware; after exhaustion record explicit unresolved state/status reason (existing outcome_unknown with reason/next_readback_at or minimal field), no tight polling, alert/authorized status. Reconcile only trusted device readback matching exact command/epoch/fingerprint and durable history; if not provable, clinical acquisition stops or operator uses qualified device procedure, no fabricated noncommit. If operator wants new gain, requires proven prior outcome or new boot/acquisition with valid physical reset/authority, not bypass same target. Preserve existing device generation and response validation. Test lost command request reply, lost device apply response, restart monitor.json, exhausted unknown readback, later request refusal and safe interruption, exact duplicate response, wrong epoch. No new generic command broker.
