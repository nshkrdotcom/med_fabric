#!/usr/bin/env bash
# A single Med leaf. The SDK runner owns dependency scheduling and receipts.
set -Eeuo pipefail
umask 077
export PYTHONDONTWRITEBYTECODE=1
fabric=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
self="$fabric/ops/qualification_leaf.sh"
usage() {
  printf '%s\n' 'Usage: ops/qualification_leaf.sh ID --evidence PRIVATE_DIR --sdk CHECKOUT' \
    '       [--artifacts MANIFEST --expectations FILE] [--volume EXT4_DIR]' \
    '       [--enospc-root OWNED_MOUNT] [--turnserver EXECUTABLE]' \
    'Runs one declared leaf in a fresh context; scheduling/resume belongs to the SDK runner.'
}
run() {
  python3 - "$PWD" "$@" <<'PY'
import json,re,sys
cwd,*argv=sys.argv[1:];safe=[];hide=False
for value in argv:
 safe.append('[REDACTED]' if hide else re.sub(r'((?:https?|postgres(?:ql)?)://)[^/@\s]+@',r'\1[REDACTED]@',value))
 hide=bool(re.fullmatch(r'--?(password|secret|token|credential|key)',value,re.I))
print(json.dumps({'cwd':cwd,'argv':safe}),flush=True)
PY
  "$@"
}
read_context() {
  [[ $# == 1 && $1 == /* && -d $1 && -O $1 && ! -L $1 ]] || exit 2
  attempt=$1
  [[ -f "$attempt/context.json" && ! -L "$attempt/context.json" ]] || exit 2
  id=$(jq -er .id "$attempt/context.json")
  sdk=$(jq -er .sdk "$attempt/context.json")
  artifacts=$(jq -r '.artifacts // ""' "$attempt/context.json")
  expectations=$(jq -r '.expectations // ""' "$attempt/context.json")
  volume=$(jq -r '.volume // ""' "$attempt/context.json")
  enospc_root=$(jq -r '.enospc_root // ""' "$attempt/context.json")
  turnserver=$(jq -r '.turnserver // ""' "$attempt/context.json")
  export MF_RELEASE_EXPECTATIONS="$expectations"
  cd "$fabric"
}
source_context() {
  [[ -z $(git -C "$fabric" status --porcelain) && -z $(git -C "$sdk" status --porcelain) ]] || {
    echo 'Focused source leaves require clean committed Fabric and SDK sources.' >&2; exit 2;
  }
  source_root="$attempt/source-context"
  if [[ ! -d $source_root ]]; then
    mkdir -m 0700 "$source_root"
    git -C "$fabric" archive HEAD | tar -x -C "$source_root"
    python3 - "$source_root/.mix_sources.json" "$sdk" <<'PYSELECT'
import json,sys
from pathlib import Path
sdk=Path(sys.argv[2]); values={name:{'path':str(sdk if name=='med_ex' else sdk/'extensions'/name)}
 for name in ['med_ex','med_ex_opus','med_ex_rtc']}
Path(sys.argv[1]).write_text(json.dumps(values,sort_keys=True)+'\n')
PYSELECT
  fi
}
source_test() {
  local project=$1; shift
  source_context
  (
    cd "$source_root/$project"
    export MIX_ENV=test
    unset MF_SOURCE_QC_EXPECT_DEFAULT
    # A new selector has its own genuine lock. Its default committed lock is
    # preserved in the copied checkout and is never rewritten for this build.
    run mix deps.get
    run mix deps.get --check-locked
    if [[ $project == apps/preview ]]; then
      run bash "$fabric/build_support/prepare_srtp_input.sh" "$PWD" "$attempt/srtp-test.json"
    fi
    run elixir "$fabric/build_support/run_project_qc.exs" native_test "$@"
    run env MED_ACTIVE_LOCK_COPY="$attempt/active-mix.lock" mix run --no-start -e '
      lock = Path.expand(Mix.Project.config()[:lockfile] || "mix.lock")
      %{type: :regular} = File.lstat!(lock)
      File.cp!(lock, System.fetch_env!("MED_ACTIVE_LOCK_COPY"))
    '
    python3 - "$attempt/source-context-proof.json" "$source_root" "$project" "$attempt/active-mix.lock" <<'PYPROOF'
import hashlib,json,sys
from pathlib import Path
out,root,project,active_lock=sys.argv[1:];root=Path(root)
paths=[root/'.mix_sources.json',root/project/'mix.lock',Path(active_lock)]
Path(out).write_text(json.dumps({'schema':'medfabric.focused_source.v1','project':project,
 'status':'passed','context':'selected','inputs':{str(p):hashlib.sha256(p.read_bytes()).hexdigest()
 for p in paths if p.is_file()}},sort_keys=True)+'\n')
PYPROOF
  )
}

installed() {
  source "$fabric/ops/detached_consumers.sh"
  mkdir -m 0700 "$attempt/installed"
  run prepare_detached_consumers "$fabric" "$artifacts" "$attempt/consumers" "$attempt/installed"
}
physical() {
  if [[ -n $enospc_root ]]; then
    run env MED_EX_ENOSPC_ROOT="$enospc_root" "$@"
  else
    run bash "$fabric/ops/with_enospc_fixture.sh" "$attempt" "$@"
  fi
}
service_leaf() {
  case $id in
    fabric-store-effect-lock)
      source_test core/store integration/effect_lock_order_test.exs --include integration ;;
    fabric-core-pg)
      source_test core/store integration --include integration ;;
    fabric-core-hapi)
      source_context
      run bash "$source_root/ops/core_host_fixture.sh" "$attempt" ;;
    fabric-exam-effects)
      source_test apps/exam integration/effect_isolation_test.exs integration/device_root_lock_test.exs integration/finalization_deadline_test.exs integration/chunk_reclamation_test.exs --include integration ;;
    fabric-exam-integration)
      source_test apps/exam integration --include integration --exclude enospc ;;
    fabric-pg-observer)
      run python3 ops/pg_lock_observer.py --self-test --evidence "$attempt/held-lock" ;;
    fabric-exam-enospc)
      physical bash "$self" __enospc "$attempt" ;;
    fabric-browser)
      run ops/verify_browser.sh --release --evidence "$attempt/browser" --installed-consumers "$attempt/consumers" ;;
    fabric-browser-relay)
      relay=(python3 "$fabric/build_support/host_inputs.py" relay --mode rest)
      [[ -z $turnserver ]] || relay+=(--turnserver "$turnserver")
      run "${relay[@]}" -- ops/verify_browser.sh --release --evidence "$attempt/browser" --local-relay --installed-consumers "$attempt/consumers" ;;
    *) echo 'Unknown owned service leaf' >&2; exit 2 ;;
  esac
}
execute_leaf() {
  case $id in
    fabric-source-default-*)
      app=${id##*-}
      run ops/qc_fabric_sources.sh --context default --app "$app" --evidence "$attempt/source.json" ;;
    fabric-source-*)
      cell=${id#fabric-source-}; transport=${cell%-*}; app=${cell##*-}
      if [[ $transport == registry ]]; then
        selection='{"med_ex":{"hex":"med_ex","repo":"hexpm"},"med_ex_opus":{"hex":"med_ex_opus","repo":"hexpm"},"med_ex_rtc":{"hex":"med_ex_rtc","repo":"hexpm"}}'
        run env MED_EX_SOURCE="$selection" ops/qc_fabric_sources.sh --context selected \
          --app "$app" --evidence "$attempt/source.json"
      else
        run env MF_SOURCE_QC_APP="$app" MF_SOURCE_QC_PROOF="$attempt/source.json" \
          "$sdk/build_support/qualify_sources.sh" "$sdk" "$attempt/source-cache" "$transport"
      fi ;;
    fabric-projects)
      source_context
      (cd "$source_root"
       run mix setup
       run mix setup --locked
       run mix quality --release)
      python3 - "$source_root" "$attempt/locks" <<'PYLOCKS'
import hashlib,json,shutil,sys
from pathlib import Path
root,out=map(Path,sys.argv[1:]);out.mkdir(mode=0o700);proof={}
for path in sorted(root.rglob('mix.lock')):
 relative=path.relative_to(root)
 if any(part in ('deps','node_modules') for part in relative.parts):continue
 if not path.is_file() or path.is_symlink():raise RuntimeError('Invalid active lock: '+str(path))
 target=out/('__'.join(relative.parts));shutil.copyfile(path,target)
 proof[str(relative)]={'file':str(target),'sha256':hashlib.sha256(target.read_bytes()).hexdigest()}
if not proof:raise RuntimeError('No genuine source-context locks were produced')
(out/'inputs.json').write_text(json.dumps(proof,sort_keys=True)+'\n')
PYLOCKS
      ;;
    fabric-open-deadline)
      source_test apps/handheld test/open_deadline_test.exs test/spool_receipt_test.exs test/session_cleanup_test.exs ;;
    fabric-control-retry)
      source_test core/store test/control_retry_test.exs ;;
    fabric-root-policy)
      source_test apps/exam test/root_policy_test.exs test/root_budget_test.exs \
        test/root_ownership_test.exs test/root_fail_stop_test.exs \
        test/chunk_reclamation_test.exs ;;
    fabric-timing-collector)
      run elixir ops/timing_collector_test.exs
      source_context
      (cd "$source_root/apps/exam"; run env MIX_ENV=test mix deps.get
       run env MIX_ENV=test mix deps.get --check-locked
       run env MIX_ENV=test mix run --no-start "$fabric/ops/timing_collector_benchmark.exs" --output "$attempt/collector-cost.json") ;;
    fabric-harness)
      run python3 -m unittest discover -s ops -p '*_test.py'
      run node --test ops/handheld/media_oracle_test.mjs
      run elixir ops/handheld/process_lab_test.exs
      run elixir ops/handheld/oracle_test.exs
      run elixir ops/handheld/soak_test.exs ;;
    fabric-pg-observer|fabric-store-effect-lock|fabric-core-pg|fabric-exam-effects|fabric-exam-integration|fabric-exam-enospc)
      run ops/qc_services.sh run --keep-failure --postgres-only -- bash "$self" __service "$attempt" ;;
    fabric-core-hapi)
      run ops/qc_services.sh run --keep-failure -- bash "$self" __service "$attempt" ;;
    fabric-installed-exam|fabric-installed-handheld|fabric-installed-preview)
      installed
      # Installation already verifies each contract before attaching runtime
      # configuration. Only Handheld adds an installed behavioral suite here.
      if [[ $id == fabric-installed-handheld ]]; then
        (cd "$attempt/consumers/handheld"; run env MIX_ENV=prod mix run --no-start \
          "$fabric/ops/installed_contracts.exs" handheld tests "$fabric")
      fi ;;
    fabric-browser|fabric-browser-relay)
      installed
      run ops/qc_services.sh run --keep-failure -- bash "$self" __service "$attempt" ;;
    fabric-preview-direct|fabric-preview-relay|fabric-preview-private)
      installed
      project="$attempt/consumers/preview"
      if [[ $id == fabric-preview-private ]]; then
        run bash build_support/check_srtp_source.sh "$project" "$attempt/private-preview" "$attempt/private-srtp.json"
        project="$attempt/private-preview"
      fi
      if [[ $id == fabric-preview-relay ]]; then
        relay=(python3 "$fabric/build_support/host_inputs.py" relay --mode static)
        [[ -z $turnserver ]] || relay+=(--turnserver "$turnserver")
        run "${relay[@]}" -- node ops/browser/preview.mjs --project "$project" --evidence "$attempt/preview.json" --relay
      else
        run node ops/browser/preview.mjs --project "$project" --evidence "$attempt/preview.json"
      fi ;;
    fabric-handheld-enospc)
      installed
      physical bash -ec 'cd "$1"; MIX_ENV=prod mix run --no-start "$2" handheld enospc "$3"' \
        enospc "$attempt/consumers/handheld" "$fabric/ops/installed_contracts.exs" "$fabric" ;;
    fabric-paired-open|fabric-paired-restart|fabric-paired-faults|fabric-command-recovery|fabric-fault-*|fabric-native|fabric-soak-*|fabric-reconnect-*)
      native=(--evidence "$attempt/native" --artifacts "$artifacts" --expectations "$expectations" --keep-failure)
      case $id in
        fabric-native) native+=(--suite all --preview isolated) ;;
        fabric-paired-open) native+=(--suite paired-baseline --preview isolated) ;;
        fabric-paired-restart) native+=(--suite paired-restart --preview off) ;;
        fabric-paired-faults) native+=(--suite paired-faults --preview off) ;;
        fabric-command-recovery) native+=(--suite command-recovery --preview off) ;;
        fabric-fault-*) seam=${id#fabric-fault-}; seam=${seam//-/_}; role=audio
          [[ $seam != manifest_install && $seam != db_completion ]] || role=all
          native+=(--suite fault --fault "$seam.$role" --preview off) ;;
        fabric-soak-diagnostic) native+=(--suite soak --seconds 60 --preview isolated --volume "$volume") ;;
        fabric-soak-*) native+=(--suite soak --seconds 1740 --preview "${id#fabric-soak-}" --volume "$volume") ;;
        fabric-reconnect-*) native+=(--suite soak --seconds 1740 --preview isolated --volume "$volume" --reconnect-at "${id#fabric-reconnect-}") ;;
      esac
      run ops/qc_native.sh "${native[@]}"
      if [[ $id == fabric-soak-diagnostic ]]; then
        jq -e '.storage_revision == 4 and .passed and .required_suites == ["soak"] and
          .skipped_required == [] and .scenarios.soak.requested_seconds == 60 and
          .scenarios.soak.performance.collector.status == "complete" and
          .scenarios.soak.performance.collector.dropped_events == 0 and
          .scenarios.soak.preview.status == "complete" and
          .scenarios.soak.preview.firstFailure == null' "$attempt/native/native.json" >/dev/null
      fi ;;
    *) printf 'Unknown declared Med leaf: %s\n' "$id" >&2; exit 2 ;;
  esac
}
if [[ ${1:-} == __service || ${1:-} == __registry || ${1:-} == __enospc ]]; then
  internal=$1; shift; read_context "$@"
  case $internal in
    __service) service_leaf ;;
    __enospc) source_test apps/exam integration/manifest_enospc_test.exs --include integration --include enospc ;;
    __registry) execute_leaf ;;
  esac
  exit 0
fi
if [[ ${1:-} == --help ]]; then usage; exit 0; fi
[[ $# -ge 1 ]] || { usage >&2; exit 2; }
id=$1; shift
evidence= sdk= artifacts= expectations= volume= enospc_root= turnserver=
while (($#)); do
  [[ $# -ge 2 ]] || { usage >&2; exit 2; }
  case $1 in
    --evidence) evidence=$2 ;; --sdk) sdk=$2 ;; --artifacts) artifacts=$2 ;;
    --expectations) expectations=$2 ;; --volume) volume=$2 ;; --enospc-root) enospc_root=$2 ;;
    --turnserver) turnserver=$2 ;; *) usage >&2; exit 2 ;;
  esac
  shift 2
done
[[ $id =~ ^fabric-[a-z0-9-]+$ && $evidence == /* && $sdk == /* && -d $sdk ]] || exit 2
python3 - "$fabric/build_support/release_matrix.json" "$id" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]));item=d['qualification_gates']['gates'][sys.argv[2]]
assert item['leaf_entrypoint']=='ops/qualification_leaf.sh'
PY
mkdir -p -m 0700 "$evidence"
[[ -O $evidence && ! -L $evidence && $(stat -c %a "$evidence") == 700 ]] || exit 2
attempt=$(mktemp -d "$evidence/attempt.XXXXXXXX")
printf 'Leaf %s: %s\n' "$id" "$attempt"
python3 - "$attempt/context.json" "$id" "$sdk" "$artifacts" "$expectations" "$volume" "$enospc_root" "$turnserver" <<'PY'
import json,sys
keys=['id','sdk','artifacts','expectations','volume','enospc_root','turnserver']
with open(sys.argv[1],'x') as f:json.dump(dict(zip(keys,sys.argv[2:])),f,sort_keys=True);f.write('\n')
PY
exec > "$attempt/command.log" 2>&1
trap 'rc=$?; printf "%s\n" "$rc" > "$attempt/exit-status"; exit "$rc"' EXIT
needs_registry=$(python3 - "$fabric/build_support/release_matrix.json" "$id" <<'PY'
import json,sys
print('true' if 'signed-registry' in json.load(open(sys.argv[1]))['qualification_gates']['gates'][sys.argv[2]]['fixtures'] else 'false')
PY
)
cd "$fabric"
if "$needs_registry"; then
  [[ $artifacts == /* && -f $artifacts && $expectations == /* && -f $expectations ]] || {
    echo 'Installed leaf requires exact artifacts and independent expectations.' >&2; exit 2;
  }
  python3 - "$attempt/registry-locks.json" "$fabric" <<'PY'
import json,sys
from pathlib import Path
root=Path(sys.argv[2]); locks=[str(root/'mix.lock'),str(root/'tools/maintainer/mix.lock')]
locks += [str(root/p/'mix.lock') for p in ['core/domain','core/store','core/interop','apps/exam','apps/handheld','apps/preview']]
assert all(Path(p).is_file() for p in locks)
Path(sys.argv[1]).write_text(json.dumps(locks)+'\n')
PY
  run elixir ops/detached_artifacts.exs with_registry build_support/release_matrix.json \
    "$artifacts" "$expectations" "$attempt/registry" "$attempt/registry-locks.json" -- \
    bash "$self" __registry "$attempt"
else
  execute_leaf
fi
printf '0\n' > "$attempt/exit-status"
run python3 "$fabric/ops/qualification_outputs.py" "$fabric/build_support/release_matrix.json" \
  "$id" "$attempt" "$evidence/result.json"
