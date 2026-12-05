# 07 — MedEx durable primitives, bounds, and disposable Preview

R05, R08, R19–R20, R23–R26, R30. Source: `med_ex/core/med_capture/lib/med_ex/storage/{file,objects,journal,root_authority}.ex`, `stream_writer.ex`; `core/med_core/lib/med_ex/{canonical_json,receipt,stream_cursor,recording_limits}.ex`; `extensions/med_ex_opus/lib/med_ex/opus/provider.ex`, `c_src/opus_encoder.c`, RTC provider; `examples/standalone_owner/lib/{standalone_owner,root_owner}.ex`; Fabric `acquisition_manifest.ex`, `spool.ex`, `spool/{batch,metadata}.ex`, `device_root_lock/filesystem.ex`, `preview_gateway.ex`, `apps/preview/lib/mf_preview/{application,feed,peer}.ex`, `core/domain/lib/mf_domain/review.ex`.

## 7.1 Shared immutable install: keep exact effects, remove duplicated code

`Objects.install/5` temp sync then link but close occurs later/ignored; Exam `AcquisitionManifest.install_new/6` similar via File.open callback; Handheld `Spool.stage!` close not checked and `link_record!` verifies existing by reading. Use one narrow MedCapture public helper `Storage.File.install_immutable/4` (internal implementation may reuse `Objects`) for byte-exact immutable install. No generalized durable database abstraction. Callers retain semantic encoding/digest and proof, root capability/path and quota checks. Reuse existing `Objects` path validation and sync hooks. Validate parent directory is qualified trusted regular directory, no symlink; create parent only through checked durable namespace creation (sync newly made directory and its parent). Temp unique exclusively created on same filesystem, no replace final. `:file.open` raw/binary/exclusive/write with restrictive permissions or verified umask; bounded bytes length/digest validated before effect. Write all bytes, `:file.sync(fd)`, **checked `:file.close(fd)` before link**. No `File.open` callback that discards close result. Temp may be deleted only if not needed as authoritative record; until successful link+dirsync, temp not acknowledged. If final exists, verify exact bytes (bounded length and digest, and canonical format as caller requires), fsync actual existing file and directory if prior install ambiguous, never overwrite or adopt same-name differing content. Existing symlink or wrong type is contradiction. Link success followed by dir sync failure is **unknown**, not pre-effect failure. Temp unlink is housekeeping, do not claim failed install after conclusive published final merely because housekeeping failed; record cleanup needed, retry recognized temp cleanup under root. Directory sync after temp unlink if required for exact namespace; on crash leftover recognized temp allowed only where current namespace policy permits. No blanket deletion of every `.tmp` file. No use of unrelated temp for recovering missing acknowledged final bytes. `Spool.clean_staging` already discards uninstalled temps on startup; they were not durable queue acknowledgments. For source production record unknown tail if temp never durably staged. Preserve spool metadata ordering: installed records + directory sync, then durable checkpoint/ACK metadata, then unlink only confirmed acknowledged records; mutable metadata uses atomic rename (replace intentional), file sync/checked close/dirsync, not immutable link helper. Preserve `Spool.Batch`, `Metadata`, event seal and inventory validation.

```elixir
# Skeleton. Effect-stage result must be produced at actual syscall boundary.
def install_immutable(dir, name, bytes, opts) do
  with :ok <- validate_trusted_target(dir, name, bytes, opts),
       {:ok, temp, fd} <- open_exclusive_temp(dir, name) do
    # write_sync_close must close exactly once and return close errors. An
    # exception before successful close never proceeds to link.
    case write_sync_close(fd, bytes) do
      :ok ->
        # Mark publishing before calling link; unknown exception can have linked.
        case link_or_verify_exact_and_sync(temp, Path.join(dir, name), bytes, opts) do
          :ok ->
            case sync_directory(dir) do
              :ok ->
                cleanup_known_temp(temp, dir) # housekeeping; final durable
                {:ok, proof_for(bytes, name)}
              error -> {:error, {:unknown, :publish_directory_sync, safe_code(error)}}
            end
          {:conflict, _} -> {:error, :immutable_conflict}
          {:no_publish, reason} -> cleanup_unpublished(temp, reason)
          {:unknown, reason} -> {:error, {:unknown, reason}}
        end
      {:error, reason} -> cleanup_unpublished(temp, reason)
    end
  end
end
```

`write_sync_close`: preserve original error and close error separately, never link after error; exact result success only if write/sync/close all :ok. Do not catch all exceptions and assume no publication. `link_or_verify_exact_and_sync` distinguishes definite error with no effect from error/exception with possible link, verifies regular file and exact data with bounded reads and rechecks path/FD identity. Existing verified path sync should use FD and checked close, dir sync after. No unknown destructive retry. `cleanup_known_temp` reports bounded telemetry on error but does not erase committed result; namespace validation recognizes exact allowed temp names/scope. Keep fault hook placement before/after sync, link and dir sync, current ENOSPC tests and deterministic receipt encoding. Delete duplicated `install_new/6` and redundant spool immutable publication routines only after call-specific tests verify semantics. Ensure MedFabric package pins include new MedCapture public helper, no compatibility wrappers retained.

## 7.2 Journal integrity without hot-path fork/exec (H1)

`Storage.File.ensure_current` calls `unchanged_current_chunk` -> `physical_chunk_stamp`; `append_admitted` calls `physical_chunk_stamp` after sync. Each invokes GNU stat through Objects. `s.chunk_hash` accumulates every byte of current chunk including preamble. `chunk_info/1` currently destructures `s.chunk_stamp`; `maybe_roll/2` takes `chunk_info(s)` before opening next file; `retire_with_prefix/1` calls `ensure_current` and then `chunk_info`. Change these call sites together. Preserve root ownership, terminal, exact FD/path identity and byte offset, envelope checksum, sync and receipt semantics. Use active-chunk rehash only at rollover/retirement, not normal checkpoints. This eliminates both per-checkpoint fork/exec and per-checkpoint whole-chunk read. H1 deliberately shifts detection timing for same-size in-place corruption under exclusive custody: a mutation already present before an intermediate checkpoint may not be detected until rollover, retirement or full cold/on-use proof. Neither size/identity nor file sync proves old bytes unchanged. Do not claim 100% immediate detection or protection against hostile concurrent writes; qualify the selected model and explicitly accept this latency. Existing local crash/power-loss acknowledged durability relies on exclusive qualified storage and sync, not resistance to arbitrary media corruption. Any contradicted proof blocks dependent exposure and triggers recovery/investigation; never silently bless new bytes.

**Checkpoint:** `ensure_current` checks retired state, current exact root scope, unsealed, regular FD/path same inode/device/type and expected size, current FD offset. No stat subprocess or whole-chunk hash. `write_preamble` uses exact FD/path/offset and required file+directory sync; initialize rolling hash from the exact preamble, stamp unset until a boundary needs it. `append_admitted` retains existing write/sync/hook order, requires expected end offset and positive native identity/size after sync; only then updates rolling hash, receipt and view. Native metadata checking does not compare timestamps as payload proof. Any post-submit error unknown, checked close per 04; no ACK on uncertain sync. Do not refresh `chunk_stamp` or use a stale stamp to build `chunk_info`.

**Offset contract and fault coverage:** `append/6` calls `ensure_current` before `maybe_roll`/`append_admitted`; a displaced current offset at that point is `{:not_committed, :chunk_changed}`, not `{:unknown, :short_write}`. Change the existing `storage_v4_test.exs` test "an incorrect physical append extent is detected before issuing a receipt" into two independent cases. (1) Move FD position before `Store.commit_batch` as today; assert unchanged entire journal bytes/receipt generation, checked close, successful cold recovery of the original receipt, and `{:error, {:not_committed, :chunk_changed}}`. (2) Displace the raw FD **after** the final pre-write offset check using existing `:before_journal_append` hook in `append_admitted/7`; preserve the old post-write `{:unknown, :short_write}` expectation and old-prefix byte assertion, no issued receipt, cold recovery rejects the malformed journal (fixture expects `:journal_header`). Use the existing `Storage.File.open_locked` `:_fault_hook` option via `F.opts(f, _fault_hook: hook)`. Install an atom-argument hook at open, leave it disarmed through initial identity append, then put `{handle.fd, handle.offset}` under a fresh test-local process dictionary key in the same raw-FD owner before `Store.commit_batch`. On `:before_journal_append`, if armed, move to `offset + 1` with `:file.position/2`, assert result and return `:ok`; other stages return `:ok`. Delete key in `after` and close using the returned handle. Force non-roll append for this fixture. No public hook API or production bypass. Assert the injected offset really changed at the exact cut. If a final pre-write check is placed after the existing hook, use a test-only injection at the actual write boundary so post-write extent remains independently exercised. A prior file sync/close is never an ACK of the failed append. T203–204.

**Roll/retire:** before rolling or producing a warm prefix, rehash full current chunk (<=16 MiB) against `:crypto.hash_final(s.chunk_hash)` using bounded 64KiB reads on a checked read FD tied to the same regular inode (writer is write-only), exact length/offset and checked close. Get one precise nanosecond `Objects.change_stamp` via bounded monitored stat after matching hash, under the exclusive root contract; check native FD/path identity and size around the read/stamp and before publication. No content mutation by any other admitted writer during proof. The stamp is a change-detection hint for warm handoff, not authentication; full hash is the proof at the boundary. Only use stamp paired with the actual verified expected hash. `chunk_info` now takes explicit verified boundary evidence, not stale state; use it to build successor preamble or retired prefix. Keep earlier rolled chunks' established hash/stamps; never refresh blindly. Verify older chunk stamps with existing precise `confirm_prefix` and cold fallback; preserve existing per-segment verification and full cold hashing. If external timestamp-preserving mutation of an older chunk is suspected, full proof is mandatory; do not promise stamp-only detection for arbitrary tampering. Preserve the existing same-size damage before retirement and warm-handoff assertions in `storage_v4_test.exs`: `retire_with_prefix/1` returns `{:error, :chunk_changed}` on hash mismatch (not a generic false or tuple kind), closes safely and never publishes a prefix; `StreamWriter.retire_with_prefix` returns that error and the verified retirement semantics remain intact. The existing displaced-FD append extent test intentionally changes as specified in the preceding offset contract. Failed boundary hash before roll stops before creating successor; failed proof during retire produces no prefix and maps the mismatch to :chunk_changed. Actual checked close/retirement remains mandatory even if proof fails. Failed rollover close retains both handle obligations, never drops prior FD.

```elixir
# Proposed direct contract, not claimed existing functions.
defp ensure_current(s) do
  with :ok <- require_current_root_epoch_open_and_unsealed(s),
       :ok <- same_fd_path_type_size_and_offset(s, s.offset), do: :ok
end

defp verify_chunk_boundary(s) do
  with :ok <- ensure_current(s),
       {:ok, digest} <- checked_current_chunk_reader_hash(s, s.offset, 65_536),
       # match_expected_hash returns {:error, :chunk_changed} on mismatch.
       :ok <- match_expected_hash(digest, :crypto.hash_final(s.chunk_hash)),
       {:ok, stamp} <- checked_boundary_stamp(s),
       :ok <- same_fd_path_type_size_and_offset(s, s.offset) do
    {:ok, chunk_info(s, stamp, digest)}
  end
end
# maybe_roll(s,true): prove boundary -> construct preamble -> existing synced
# create/roll -> checked old FD retirement. maybe_roll(s,false): no hash.
# retire_with_prefix: prove boundary -> preserve exact info -> checked close ->
# confirm all required prior provenance -> publish prefix. On failure retire safely.
# append: native precheck -> append -> offset -> sync -> native postcheck -> receipt.
```

The precise boundary helper has bounded output/time and explicit exit/reap proof; no shell. If a helper or physical reader cannot retire, follow custody policy (04), not an unbounded wait. Actual installed crypto context reuse must match existing expected rolling digest, no extra cache. Test exact maximum active chunk and paired concurrency, warm/cold successor, interruption at preamble/sync/roll/retire, inode/size substitution immediately rejected, same-size change before intermediate checkpoint may pass size check but must fail full hash at boundary or cold/use. Measure actual mutation detection interval, hash cost, checkpoint latency, helper count and RTO in the 1740s soaks. At 4 checkpoints/s, removing two external calls eliminates up to 14,400 per 30 minutes per stream (28,800 paired streams), excluding boundary helpers; estimate only. Require no checkpoint stat/payload read and one precise boundary stamp per roll/retire, existing safety assertions (with the displaced-FD case split at the actual write boundary) and full byte oracles. If H1 acceptance or performance/evidence fails, stop release and staff-review the contract, not silently add a native NIF or unqualified fallback. T95–99,T155–159,T185–187,T203–204.

## 7.3 Pure bounds and counter domains

`CanonicalJSON.decode` limits 256 MiB and nesting depth, counts commas inside arrays but not object members or total nodes. Bound per-document bytes and structural nodes before expensive decode. Expose pure `decode(bytes, limits)` as the sole direct public decode interface; require explicit caller limits with caller-specific limits for manifest, receipt, wire, spool metadata, frozen inputs; do not lower valid existing maxima without clinical/protocol approval. Scanner tracks inside string/escape, container stack and per-container entries, total value/key nodes, depth. Count object keys as well as array elements; scanner must correctly handle commas/colons/brackets in strings, escape sequences, empty object/array, malformed structure, unicode; malformed early rejection fine, valid exact canonical bytes retain identical semantics. Pre-scan can conservatively bound structural tokens if provably no legitimate boundary rejected; use actual grammar state rather than count raw bytes. Decoder retains duplicate key rejection/canonical re-encoding checks; do not accept different bytes for same signed/digested content where exact canonical required. Limits derived from actual max frames/events/manifest entries and field shapes, test exact max valid and one over. No Process, File, DB in med_core. Encoding unchanged unless profiling proves safe iodata improvement with byte identity; do not optimize by changing canonical JSON representation.

```elixir
@spec decode(binary(), map()) :: {:ok, term()} | {:error, atom()}
def decode(bytes, limits) when is_binary(bytes) do
  with :ok <- within_byte_limit(bytes, limits),
       :ok <- bounded_structure(bytes, limits), # deterministic finite scanner
       {:ok, value} <- decode_json(bytes),
       :ok <- validate_canonical_value(value, limits) do
    {:ok, value}
  end
end
```

Counter contract: receipt/stream sequence/sample counters uint64, decimal canonical string (`0` or nonzero without leading zero, <=18446744073709551615). `Domain.Review.counter/1` currently signed max; align where interpreting wire/receipt counters, not unrelated signed SQL generation/epoch/timestamp domains. Inventory counter parsing reuse pure common validation where appropriate; SQL `valid_durable_receipt` numeric already permits uint64, `DeviceCommands.request` casts durable_sample to bigint; return `::text` and parse bounded uint64, use numeric(20,0) where SQL arithmetic needed. Audit all `::bigint`, `String.to_integer`, `parseInt`, JS `Number` and DB parameter types; `BigInt` in JS only where supported, stringify canonical decimal. Independent generation counters bounded and increment guarded, do not silently widen all SQL types. Test 2^63-1, 2^63, 2^64-1, 2^64, negative, leading zero, overflow at successor, SQL/domain consistency and JSON roundtrip. Existing `Receipt.exact_prefix?`, `StreamCursor`, `RecordingLimits` and `ControlInterlock` semantics unchanged.

## 7.4 Preview: remove optional root coupling and use actual OS failure boundary

`PreviewGateway.authorize_candidate` calls `AcquisitionSessions` via effect DB under one root `preview_slot`. It does not read/write artifact root. Remove root preview slot and all associated DOWN/gate state. Keep existing bounded Gateway ETS latest slots, coalesced wakes, fixed feed workers (default 4) and signal workers (2), loopback Finch pools. Limit SQL optional authorization concurrency to one without root: serialize in existing PreviewGateway dispatch with short bounded checkout (no clinical urgent lane; existing effect read or explicitly bounded read lane); optional requests dropped/coalesced when busy, no unbounded GenServer mailbox. HTTP workers remain fixed and independent. Do not increase clinical effect pool pressure or give preview raw runtime mutation handle. Only if WP0 proves dispatch cannot remain responsive to feed wakes, move this one serialized operation to one fixed worker under the existing PreviewSupervisor. No new DB pool. Worker failure clears only local optional work; no physical clinical obligation. Preserve authority generation and exact registration checks. Preview cannot own or open evidence root. Loss of optional query must not prevent clinical capture/ACK.

Preview `Feed` has quarantine paths retaining slots/entries on uncertain Peer teardown; `Peer.retire_media` tries positive proof. Do not add per-entry indefinite cleanup state. Use existing close protocol and bounded timeout; if admitted native/media work cannot be positively retired, or quarantine would exceed existing capacity, halt Preview OS BEAM and let separate service manager terminate/reap all cgroup children before restart. If Feed/Registry supervisor restart would forget active native entries, use one_for_all or fail-stop guardian for whole Preview domain; prefer domain halt for any lost admitted custody, no new tracking DB. Preview restart is disposable: Exam Gateway treats unavailable sidecar as drop/blackout and re-registers exact authorized latest slots when healthy, never replay clinical data from preview. Preserve current finite admission and no-file contract. RTC provider may involve in-process native resources; OS restart terminates BEAM native domain, verify actual children. `opus_encoder.c` already forks watcher, Linux parent-death signal, polls closure, kills/waits child. This is useful existing cleanup, not proof every `Port.close`/PID kill waits for child exit. Keep C watcher and check actual exit/wait, use systemd KillMode=control-group and separate cgroup. No generic new native supervisor. If kernel tasks cannot retire, no replacement overlapping native ownership; report sidecar unavailable. Do not halt Exam for Preview native failure.

```elixir
# Feed retirement branch; keep successful existing proof, delete quarantine growth.
case Peer.retire_media(peer, remaining(cutoff)) do
  :ok -> remove_entry_and_reuse_capacity(entry)
  {:error, _} -> preview_domain_fail_stop(:native_cleanup_unproved)
end
```

API shape depends on existing `Peer.retire_media` return; require positive proof, don't treat every :ok from async signal as OS wait. Test installed native Opus forced exit/hang and parent death, RTC helper termination, sidecar kill, registry/Feed restart, saturation, optional DB worker death, browser/TURN reconnection, independent clinical ACK/urgent stop under preview failure. Preserve existing quarantine tests where they assert no unsafe reuse; replace forever quarantine expectation with process-domain stop and fresh service restart proof.

## 7.5 Standalone example and packaging

`StandaloneOwner.open` currently calls `RootOwner.uncertain` on any error including safe preflight. Use explicit pre-effect/unknown result contract from 04/07; known refusal releases claims, retired unknown recovers only the affected gate, unproved retirement stops domain, exact cold successor recovery demonstrated using current `Storage.recover` and predecessor proof. Share only lock helper, not clinical pools/policy. Example work P2, but if public SDK guarantees depend on example owner, qualification lane remains required. `med_ex_opus`/`med_ex_rtc` are optional SDK packages; verify their teardown and installation pins and no pure core dependency reversal. Root project and maintainer scripts build correct detached package hashes, direct version/pin updates, no legacy install helpers.
