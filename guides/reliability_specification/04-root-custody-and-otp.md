# 04 — Root custody, OTP and physical ingress

R04–R08, R13, R20, R23, R25, R27, R30. Anchors in `med_fabric/apps/exam/lib/mf_exam/{device_root_lock.ex,device_root_lock/{gate,ledger,filesystem,control}.ex,acquisition_ingress.ex,acquisition_manifest.ex,acquisition_finalizer.ex,acquisition_recovery.ex,chunk_reclamation.ex,exam_application.ex}`; `mf_exam_web/acquisition_socket.ex`; SDK `storage/root_authority.ex`, `storage/file.ex`, `stream_writer.ex`; Standalone `root_owner.ex`; Handheld `spool.ex`.

## 4.1 Root guardian and bounded custody policy

Separate three questions: **is the root exclusively owned? has the actual local operation retired? what durable clinical effect occurred?** Unknown journal/SQL outcome is not by itself unknown physical custody. A stream with positively closed handles may be recovered under its existing poisoned gate while unrelated streams continue. Root/guardian loss, unproved physical retirement, or interrupted destructive maintenance requires OS-domain stop. Keep independent flock/guardian; never unlock while any physical obligation remains. Root GenServer performs no blocking disk/DB/helper work.

Source proof: `Storage.File.bounded/2` starts a monitored ephemeral worker, replies via alias and exits normally; caller timeout can leave that worker alive. `root_ownership`/`RootAuthority.request` currently register it as a writable consumer even for verification. `StreamWriter` returns `{:error, {:unknown, reason}}` with normal stop on storage faults; `terminate/2` discards close result. `Storage.File.close` sets its atomics retired flag before close, releases global path lock in `after`, and a second call can mask failed close. Normal DOWN cannot prove retirement; equally, blanket halt on every normal ephemeral completion or ENOSPC is wrong. Fix actual lifecycle before changing root policy.

| Obligation | Positive release | Failure action |
|---|---|---|
| Check-only root proof / SQL read | exact root capability checked, no physical admission | no writable consumer or poison |
| Scoped read / bounded verification | actual worker and all read FDs retired, no pending helper | fence reads/reclaim while live; escalate if bounded retirement/custody cannot be proved |
| Pre-effect opening/gate/reservation | no operation admitted, all created resources positively retired | release exact reservation/gate |
| Admitted writer/prepare/install | actual owner proves all FDs/helpers retired; exact result class recorded | known retired unknown → stream-local poisoned gate; unproved retirement → root halt |
| Verification job | actual task and every nested read/write scope retired, exact SQL phase or durable run recovery | retire slot; back off/park durable run; unproved admitted writer → halt |
| Source reservation | exact SQL decision plus physical/source retirement | retain logical authority until recheck, do not clear from DOWN |
| Destructive maintenance | proven pre-unlink refusal or all attempted deletions + required sync complete | unknown post-unlink → domain halt |
| Root/guardian | no scopes live/unproved, independent lock retirement | unexpected loss → immediate domain halt |

Reuse root gate/resource/job ledger and actual worker monitor refs. Proof-only `RootAuthority.check` and `request` validate exact root capability without registering accidental writer lifetime; explicit enrollment of actual physical read/write consumer before first open/mutation (including recovery sync, rollover, successor, object install), bound to root runtime epoch/acquisition/stream/fence or maintenance scope. Each scope has opaque token, owner pid/ref, stage and deadline; no general new lease database. A writer holds scope over its whole lifetime; bounded workers enroll themselves, not caller, and nested operations reuse scope or hold explicitly tracked child scopes. Read-only playback also enrolls for reclamation exclusion. Root epoch changes invalidate warm capability on cold recovery. Check all current SDK and host call sites, including Standalone; no raw writer bypass.

**SDK retirement contract:** `close` transitions open → closing → closed only after checked `:file.close == :ok` for every owned handle, no helper outstanding and local path lock release. If close errors, mark close_unknown, never return :ok from a second call or release as if known safe. Preserve any earlier FD on failed rollover close in scope; do not lose it when replacing state. Apply checked close to write_preamble/open errors, rollover, sync_recovered, `Journal.fold`/Objects read/write cleanup and all bounded workers. Track actual operation and return proof from source of effect, not by inferring from reason atoms. Clean close is not a durability proof. A successful sync followed by unknown SQL projection remains unknown until exact reconciliation. `StreamWriter` explicitly retires before reporting stop/error; terminate is fallback, not blanket proof. Checked `finish_consumer` RPC before returning to caller (and before normal exit) must carry exact result class `:not_started | :completed | :retired_unknown`. On lost completion reply query exact root token/status while actual worker lives; if release cannot be proved, fail closed. Root process monitors actual worker, no generic poll for dead OS syscalls.

```elixir
# Shapes; actual SDK functions own checked close and helper retirement.
def finish_scope(root, token, physical, outcome) do
  with :ok <- checked_close_all(physical),
       :ok <- prove_helpers_retired(physical),
       :ok <- release_local_path_lock(physical),
       :ok <- RootAuthority.finish_consumer(root, token, outcome) do
    {:retired, outcome}
  else
    error -> {:retirement_unproved, error}
  end
end
# In bounded worker, finish scope before publishing result and exiting normally.
# In root, verify exact epoch/owner/ref/token/stage; update obligation and gate
# atomically. :retired_unknown holds gate+reservation for scoped cold proof;
# :completed may still require SQL projection. Remove actual consumer monitor
# after positively accepted retirement; later DOWN is stale, regardless reason.
def handle_info({:DOWN, ref, :process, pid, reason}, s) do
  case exact_live_obligation(s, ref, pid) do
    nil -> {:noreply, s}
    %{stage: :pre_effect} = c -> {:noreply, release_if_no_effect(s, c)}
    %{mode: :write} -> fail_stop({:physical_retirement_unproved, reason})
    %{mode: :read} = c -> retire_read_or_fence_reclaim(s, c, reason)
  end
end
```

Do not interpret abnormal exit *after accepted positive retirement* as a live writer. Normal exit *without* positive retirement of admitted writable work is also unsafe. On deadline fence new work, ask actual owner to retire; timeout of caller/alias or sending `:kill` is not proof. Set bounded grace (initial 30s) beyond cutoff; if admitted physical scope still unproved, halt domain. Read-only failure with no writer can be local provided reader retirement and reclaim exclusion are proved; a stuck helper exhausting domain safety may require stop. Root guardian independently observes owner and lock loss, not scheduler state. Kernel D-state and failed media may defeat finite shutdown/RTO; never start overlapping owner. Test real halt in disposable OS process, not unit test BEAM. No cleanup-probe loop.

## 4.2 Ingress lifecycle — one cleanup path

`open_reserved` reserves attempt before successor/open; safe refusal leaks reservation, timer handler discards retirement result. Carry exact gate/reservation, actual opening/worker scope, writer pid, admitted effect, last proven receipt and projection status through one explicit state transition. Reserve → prepare successor (actual effect) → track writer immediately → authorize/admit exact effect → durable checkpoint → project. Known no-effect releases attempt_quiescent then gate. Completed successor preparation with later writer refusal requires exact installed prefix reconciliation, not pretend no action. Unknown physical result after positive close holds **only the affected stream**; root changes gate to retired_unknown, retains resource/source reservations until existing `recover_gate`/`settle_gate`/`unpublished_quiescent` predicates prove exact durable prefix or safe unpublished absence. On next authorized reconnect or fair settlement, cold recover under exact gate; never open a second writer before reconciliation. Persisted attempt/receipt facts are authority; no new durable poison database. If recovery cannot establish prefix, explicitly block affected stream/settlement with visible reason, preserve evidence; no permanent hidden resource leak. Failure to prove actual retirement (including close failure) halts domain.

Keep short `Effects.authorize_effect` SQL transaction, effect pool probe, single-use `DeviceRootLock.admit_effect`, physical SDK I/O outside SQL and short `Effects.project_effect` exact receipt tx. Prior-authorized operation can complete after cutoff/revoke and project exact receipt; no new admission after cutoff. `Closed` handling unchanged. No ACK on unknown sync/SQL; exact identity/digest recovery only. Root gate release requires physical retirement and either exact projection or explicit retained recovery ownership; do not release reservation solely because writer pid disappeared.

```elixir
# Ingress common exit; result of actual StreamWriter.retire/1 is mandatory.
defp stop_stream(s, reason) do
  case retire_actual_writer_and_opening(s) do
    {:retired, proof, s} ->
      case reconcile_or_classify(s, proof, reason) do
        {:no_effect, s} -> release_attempt_and_gate!(s)
        {:projected, s} -> release_attempt_and_gate!(s)
        {:unknown, s} -> retain_stream_gate_for_cold_recovery!(s)
      end
      {:stop, :normal, clear_local_ownership(s)}
    {:retirement_unproved, _} -> fail_stop(:writer_not_retired)
  end
end
# open_reserved safe refusal and checkpoint_due error both use this path;
# ownership is tracked even if prepare/open returns error after creating FD/pid.
```

A retired ENOSPC/unknown stream is not a reason to kill healthy captures. Cold recovery may require more disk or operator action; no false ACK, no deleting evidence to regain progress. Exact stream gate prevents conflicting open while a previous result is reconciled. Repeated local failures back off via existing authority/settlement mechanisms. No in-VM generic recovery supervisor or retry loop.

## 4.3 Source admission and cold rebuild

Existing root enforces one active source namespace in memory (`Ledger.source_eligible?`); SQL session authority is durable and per acquisition/profile; root cannot forget admitted source after crash. Keep a single source reservation with exact acquisition id, binding identity, generation, owner monitor, phase `reserved` before SQL / `confirmed` after SQL (use existing map, not new DB queue). When socket sends `admit_source`, reserve before SQL admission. Frozen read-only disclosure already bypasses root source reservation in `AcquisitionSocket.reserve_source/2` based on Store phase; preserve that branch, recheck phase under SQL admission and never open source without confirmed capturing root reservation. If SQL says known refusal, abandon reservation only if no physical children exist. If SQL commit unknown, query exact durable acquisition/session identity and boot/descriptors/generation under read authority; SQL stores a lease hash, not recoverable plaintext, so do not manufacture/reveal a lease from a read. A fresh authorized exact-identity hello rotates a new binding via existing `S.admit` only after root reservation is retained/re-established; if confirmed, retain reservation and respond only to authorized same binding; if known absent/no admission release; if unknown after bounded check, stop affected domain (or retain until safe cold recovery). `confirm_source` failure cannot be ignored; no hello success before root confirmation. Monitor actual socket owner; if it dies while confirmed SQL capturing, keep logical source ownership for reconnect, not tied to dead PID; no new source until durable expiry/stop and quiescence. Unconfirmed reservation with no possible SQL submission can release; if SQL may commit, not merely because DOWN arrived. Durable authority and physical obligation lifetimes differ.

At startup with root lock, verify all current sessions and attempt proofs, determine the eligible current active source set (source policy across deployment, include reserved states only as they actually claim the global slot). Reconstruct root session from exact SQL binding and existing physical evidence before readiness. If more than one incompatible confirmed active source appears, do not choose arbitrarily; block startup/explicit recovery. Pending acquisition whose sources are quiesced may release source before verification finishes, only if no gates, openings, effects, resources or writers for that acquisition. Keep existing verification capacity constraint where relevant; never release based solely on `resources` absent. Test reconnect before/after root restart, lost SQL admit reply, socket death between SQL and confirm, competing new source, expired source awaiting finalization, source reservation with opening but no resource. Use exact authority predicate same as Store; no new root durable ledger.

## 4.4 Shared lock/guardian primitive

Extract only lock acquisition + bounded handshake + independent guardian + release contract from three copies, into `med_ex/core/med_capture/lib/med_ex/storage/root_lock.ex` (name proposed). Keep deployment marker formats, root-specific capacity/policy, path validation, startup recovery in hosts. Use current `flock` executable/protocol with argument vector (no untrusted shell string), exclusive nonblocking or bounded wait, lock file never replaced while in use. Root marker initialization must be checked under lock; parent creation and directory sync as needed; if lock file creation concurrent, open existing inode safely, no symlink. Existing owner/inode consistency checks remain. `Port.open` data stream may fragment. Accumulate exactly bounded expected token with one absolute deadline, accept only exact newline frame; handle exit_status/EOF before token, unexpected bytes fail. Monitor guardian independent of root supervisor. Ensure helper process owns port until owner proof; transfer only via explicitly verified port ownership and monitor; don't drop custody in handshake race.

```elixir
defp await_lock(port, acc, deadline) do
  left = deadline - System.monotonic_time(:millisecond)
  if left <= 0 do
    {:error, :artifact_lock_timeout}
  else
    receive do
      {^port, {:data, part}} when is_binary(part) ->
        bytes = acc <> part # bound part and accumulator before concat in code
        cond do
          bytes == "locked\n" -> :ok
          byte_size(bytes) < 7 and String.starts_with?("locked\n", bytes) ->
            await_lock(port, bytes, deadline)
          true -> {:error, :invalid_lock_protocol}
        end
      {^port, {:exit_status, _}} -> {:error, :lock_owner_exited}
      # handle EXIT/EOF according to actual Port options, not mailbox guesses
    after
      left -> {:error, :artifact_lock_timeout}
    end
  end
end
```

Check port still alive and guardian registered before success; handshake timeout tears down helper and verifies lock not held or stops domain if uncertain. Release sequence: all actual effects retired, notify guardian with exact authorization, close port/wait exit or prove flock released, only then return normal; failure stop OS domain. Fault tests send fragmented token at every split, extra token/bytes, exit before/after handshake, root substitution, second owner, guardian kill and shutdown. Do not add generic supervisor framework in SDK; pure med_core unchanged.

## 4.5 Supervisor tree and restart ownership

Use two levels, not a single `rest_for_one` list containing independent runtime workers and Endpoint. Preserve the structural recovery-before-listening guarantee. The source `exam_application.ex` starts Endpoint before background under `rest_for_one`; merely reversing those siblings would let background restart-intensity exhaustion terminate a healthy Endpoint. Separate startup dependency ordering from runtime fault isolation. The actual Preview media sidecar remains a separate OS service; the optional in-Exam preview subtree is only gateway/authorization work.

```text
Exam.Supervisor (rest_for_one, in start order)
  01 PubSub
  02 DeviceRootLock / independent guardian
  03 ordinary DB pool
  04 urgent DB pool
  05 effects DB pool
  06 schema validation / bootstrap (:ignore on success)
  07 AcquisitionRegistry
  08 Writers (DynamicSupervisor, one_for_one)
  09 recovery (:ignore on success)
  10 RuntimeSupervisor (one_for_one)
       01 BackgroundSupervisor (one_for_one)
            AcquisitionExpiry
            DeliveryWorker
            ChunkReclamation (read-only scrub scheduling also here)
            SettlementSupervisor (one_for_all)
              01 SettlementTaskSupervisor
                 bounded temporary verification tasks (never auto-restart)
              02 AcquisitionFinalizer
       02 PreviewSupervisor (optional, one_for_one; no clinical custody)
       03 ExamWeb.Endpoint
```

`RuntimeSupervisor` is the only outer child after recovery. OTP starts children in list order and stops in reverse; thus Endpoint starts only after recovery and is the first runtime child stopped during coordinated shutdown or earlier dependency restart. `one_for_one` isolates the exit/restart of BackgroundSupervisor or PreviewSupervisor from the live Endpoint, and an Endpoint-only restart from healthy background work. Do not run preview as a clinical startup dependency: optional remote unavailability is a normal disabled/busy condition, not a failing child start. Keep the existing no-lab, server-disabled test configuration nonclinical; it must not bypass production recovery. Reuse the existing background start function/child spec where sufficient; separate supervisor names in the tree denote ownership boundaries, not a requirement for unnecessary wrapper modules. Explicitly configure and qualify finite restart intensity/period at each level (including aggregate runtime parent), no infinite restart loop. The grouping does **not** guarantee Endpoint survival when RuntimeSupervisor itself exhausts its budget, or when a physical custody breach requires service-domain stop. These are intentional escalation boundaries, not ordinary preview outage behavior. Treat persistent optional failure as degraded/disabled and alert rather than deliberately crashing on normal sidecar unavailability.

**Runtime parent failure:** an outer restart of child 10 alone would not re-run child 09. Do not silently start a second runtime tree on the same root epoch. Reuse root's epoch admission state: bind the actual RuntimeSupervisor PID exactly once per recovered epoch, synchronously in its `init/1` before starting children; monitor it and fence admission on loss. A subsequent attempt to start RuntimeSupervisor on an already consumed epoch fails closed and requests OS-domain stop, even if the old PID is gone. Check consumed binding before a generic unreconciled refusal so the retry cannot spin locally on the same epoch. No new recovery coordinator. On a planned earlier-child restart, child 09 first proves old scopes retired, rotates epoch and clears the binding, so new runtime bind is legitimate. On normal complete service shutdown there is no rebind; a DOWN fences, not an unconditional halt for a proved orderly stop. This prevents an intensity breach or failed child start from creating a new listener on stale custody. Root guardian loss or unproved effect retirement still halts immediately per 4.1. Explicitly validate live bound runtime PID along with the critical dependencies on new runtime admission. Recovery-only calls use their scoped recovery capability before runtime bind.

Monitor actual pool supervisor/process and critical Writer/Registry ownership dependencies from root; routine DB connection replacement inside healthy pool is not whole-domain restart. On dependency DOWN, synchronously fence new runtime root gates/effects/source reservations (`reconciled=false`); all runtime calls require current generation, live dependencies and admission state. Root must not rely on DOWN delivery ordering alone: validate live registered dependency PIDs before new physical admissions, and exact epoch on every delayed capability. Existing admitted physical work may retire/project exact prior effect; no new work. Endpoint stops first **within RuntimeSupervisor** on reverse shutdown. Old background workers (including HTTP and temporary verification tasks) are supervised, not unlinked spawn_monitor orphans. No stale task auto-restart with old run token.

At beginning of recovery, `reset_for_recovery` under root calls: require old dependency subtree stopped and zero live/unproved physical scopes/readers/writers/maintenance/helper obligations; if any admitted obligation unproved or still live after bounded teardown, fail-stop. Old logical SQL ambiguity is not physical custody loss, but must be reconciled from SQL. Only after zero-scope proof clear stale *runtime metadata* gates, sessions, resource reservations, job slots, warm handoffs/timers and runtime binding; retire old runtime capability epoch; do not clear persisted facts or assume absence. Keep independent flock/guardian lifetime continuous, rotate root runtime epoch/capability (not guardian lock ownership token). Permit only exact recovery caller scoped operations while unreconciled; old clients/epoch messages rejected, fresh runtime dependencies installed under root. Reconstruct source/attempt/resource claims from authoritative SQL and native proof, normalize stranded settlement run markers (05), no persisted receipt overwritten based on old map.

Schema child checks/bootstraps exact deployment/schema/durability and validates configuration, but does not open configured encounters. Move `open_encounters` strictly after successful cold namespace/attempt/source proof **and** interrupted-run normalization; it runs before the final root-ready transition, using the existing idempotent encounter operation and checked SQL results. If any earlier proof fails, no configured encounter or encounter export is opened/changed by startup (`Encounters.open/2` can insert both relations). This is not a promise of zero recovery DML on a rejected boot: earlier authorized exact receipt projections and baseline bootstrap may be durably committed and must remain; do not roll them back or erase them to simulate atomic boot. If configured encounter opening itself fails, no listener, and any positively committed valid openings remain for exact idempotent retry. Validate the complete config before mutation. Recheck critical dependencies before reconciled. Only then bind and start RuntimeSupervisor.

```elixir
# Structural recovery child; initial boot AND earlier-child rest_for_one restart.
with {:ok, epoch} <- DeviceRootLock.reset_for_recovery(root, exact_dependency_pids()),
     :ok <- AcquisitionRecovery.startup(context, epoch),
     :ok <- Settlement.recover_interrupted_runs(context, epoch),
     :ok <- open_encounters_after_recovery(context, epoch),
     :ok <- DeviceRootLock.reconciled(root, epoch) do
  :ignore
end
# Proposed RuntimeSupervisor.init/1 shape, in actual supervisor process.
# bind_runtime checks recovery complete, current deps, unused epoch; monitor self().
:ok = DeviceRootLock.bind_runtime(root, epoch, self())
Supervisor.init([background_spec] ++ optional_preview_specs ++ [endpoint_spec],
  strategy: :one_for_one, max_restarts: runtime_max, max_seconds: runtime_window)
# SettlementSupervisor.init/1, permanent task-supervisor + scheduler children:
Supervisor.init([settlement_tasks_spec, finalizer_spec],
  strategy: :one_for_all, max_restarts: settlement_max, max_seconds: settlement_window)
```

**Finalizer/task lifetime is one restart unit.** Task supervisor starts first, scheduler second; either permanent child failure terminates the surviving sibling before restarting the pair. When scheduler fails, old task supervisor must drain its children before replacement scheduler scans durable runs. When task supervisor fails, scheduler is stopped before fresh task capacity becomes usable. A scheduler genserver merely starting again is never evidence that its tasks exited. Tasks are temporary and tied to the old epoch/run; actual task pids are registered with root independently. Use explicit bounded cooperative cancellation/retirement and checked physical scope completion; OTP shutdown/DOWN alone is not retirement. A task still alive past grace or an admitted write scope that cannot prove retirement stops the OS domain, not blind `:brutal_kill` and continue. Initial 30s retirement grace /45s worker shutdown /90s service stop remain qualification inputs; allow enough parent supervisor shutdown budget for bounded child drainage. At a replacement scheduler's first scan require old task subtree gone and root proof, before considering any run stranded. No adoption protocol or second scheduler. If no stranded run and all old scopes positively retired, restart locally. If a durable run is still armed, retain the deliberately conservative cold-reset policy (05): fence and stop Exam OS domain before launching more work, even for a lost arm before spawn; no full root reset under live Endpoint. This exception is confined to settlement uncertainty; it is not an escalation on unrelated Delivery/Preview failures. Earlier dependency restart already running structural recovery may normalize those tokens instead. Test sibling restart, nested and aggregate intensity exhaustion, task drainage, bind/rebind, planned stop, stale callbacks and each pool position (T193–196 plus existing T62–65,T139–154). No requirement to restart root guardian just because one PostgreSQL connection reconnects.

## 4.6 Failure-to-action table

| Situation | Expected operational result |
|---|---|
| pool queue:false refusal, no physical admission | retry bounded, release pre-effect claims, no halt |
| SQL commit ambiguous before physical admission | read exact identity; if cannot resolve, refuse effect; no ACK |
| SDK sync completed but projection lost | exact cold or live receipt reconciliation; no duplicate payload; no ACK until projected |
| Clean checked close after ENOSPC/unknown write | scoped stream gate held for cold proof; other streams continue |
| Pool process restarts while root survives | fence runtime; reset only after zero-scope proof; new epoch, cold rebuild before Endpoint |
| write helper dies after admitted effect | immediate domain fail-stop; kernel/cgroup + lock proof, cold journal verification |
| timer fires after known complete retirement | stale timer ignored; gate/resource reusable |
| worker receives shutdown while read check only | no writable poison; ordinary bounded cleanup |
| destructive worker dies after unlink possible | no additional deletion or admission; cold recovery verifies remaining namespace |
| root lock/guardian exits unexpectedly | whole domain stop, no root-only OTP restart |
| optional preview HTTP caller dies / optional subtree restart within runtime budget | bounded worker/subtree recycled, existing clinical Endpoint and unrelated captures unaffected |
| background subtree exhausts its own intensity, no unsettled physical custody | RuntimeSupervisor restarts that subtree only; Endpoint PID and sockets survive |
| RuntimeSupervisor itself exits or exhausts its budget | fence old runtime epoch; reject same-epoch rebind; cold OS restart if unexpected; no second listener on stale state |
| Finalizer-only crash, old task still alive | one_for_all drains old task subtree first; no new scan or work while live; unproved or stranded custody follows conservative cold reset |

Log bounded stable reason and aggregate age/count, not raw SQL/device identifiers. Any fail-stop loop repeating same deterministic contradiction must stop readiness and alert; service manager restart with bounded backoff/rate, operator handles. No silent indefinite retry and no automatic deletion to restore liveness.
