#!/usr/bin/env bash
# Release stages. Run through ops/qualify_release.sh in isolated worktrees.
# Reuses the repository QC, candidate, service, archive and native runners.
set -Eeuo pipefail
umask 077
export PYTHONDONTWRITEBYTECODE=1
fabric=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
sdk=${MF_QUALIFICATION_SDK:-}
self="$fabric/ops/qualify_release_stages.sh"
stages=(prerequisites dependencies static fast candidates slow)

fail() {
  printf 'FAIL %s\n' "$*" >&2
  if [[ -n ${log:-} ]]; then printf 'FAIL stage=%s %s\n' "${stage:-initialization}" "$*" >> "$log"; fi
  exit 1
}
unexpected() {
  local status=$1 command=$2 line=$3
  printf 'FAIL stage=%s exit=%s line=%s command=%s\n' "${stage:-initialization}" "$status" "$line" "$command" >> "$log"
  banner "FAIL stage=${stage:-initialization} exit=$status line=$line; see $log"
  exit "$status"
}
banner() { printf '%s\n' "$*" >&3; }
failure_stage() {
  if [[ -n ${run:-} && -f "$run/current-stage" ]]; then
    cat "$run/current-stage"
  else
    printf '%s\n' "${stage:-initialization}"
  fi
}
run_at() {
  local seconds=$1 directory=$2 status=0
  shift 2
  {
    printf '\n[%s] stage=%s cwd=%q command=' "$(date -u +%FT%TZ)" "$stage" "$directory"
    printf '%q ' "$@"
    printf '\n'
  } >> "$log"
  (
    cd "$directory" || exit 1
    # timeout owns a separate process group. Forward terminal cancellation to
    # its supervisor and wait for the group before releasing the worktree.
    cancel_command() {
      trap '' HUP INT TERM
      if [[ -n ${command_pid:-} ]]; then
        kill -TERM "$command_pid" 2>/dev/null || true
        wait "$command_pid" || true
      fi
      exit "$1"
    }
    trap 'cancel_command 130' INT
    trap 'cancel_command 143' TERM
    trap 'cancel_command 129' HUP
    timeout --signal=TERM --kill-after=30s "${seconds}s" "$@" <&0 &
    command_pid=$!
    wait "$command_pid"
  ) >> "$log" 2>&1 || status=$?
  printf '[%s] stage=%s exit=%s\n' "$(date -u +%FT%TZ)" "$(failure_stage)" "$status" >> "$log"
  if ((status)); then
    banner "FAIL stage=$(failure_stage) exit=$status; command and output: $log"
    printf 'Failing command: ' >&3; printf '%q ' "$@" >&3; printf '\n' >&3
    if [[ $stage == host-preflight ]]; then tail -n 20 "$log" >&3; fi
    exit "$status"
  fi
}
phase_begin() { stage=$1; banner "START $stage"; printf '%s\n' "$stage" > "$run/current-stage"; }
phase_end() { printf 'PASS\n' > "$run/$stage.status"; banner "PASS  $stage"; }

clean() {
  [[ -z $(git -C "$1" status --porcelain) ]] || fail "Review and commit source or lock changes before rerunning: $1"
}
check_candidate_revisions() {
  local manifest="$candidates/candidate-inputs.json" checked
  [[ -f "$manifest" && ! -L "$manifest" ]] || fail 'Build exact selected release archives before resuming'
  [[ -f "$run/expectations.json" && ! -L "$run/expectations.json" ]] || fail 'Missing independently resolved expectations'
  checked=$(mktemp -d "$run/input-verification.XXXXXXXX")
  elixir "$fabric/ops/detached_artifacts.exs" inputs "$fabric/build_support/release_matrix.json" \
    "$manifest" "$run/expectations.json" "$checked/verified.json"
  python3 - "$run/expectations.json" "$run/source-repositories.json" "$fabric/build_support/release_matrix.json" <<'PYREF'
import json,subprocess,sys
expected,repos,matrix=(json.load(open(p)) for p in sys.argv[1:]); catalog={p['name']:p for p in matrix['packages']}
for name,item in expected['packages'].items():
 if item['origin']=='candidate':
  actual=subprocess.check_output(['git','-C',repos[catalog[name]['repository']],'rev-parse','HEAD'],text=True).strip()
  assert item['source_revision']==actual, 'Candidate source differs from frozen head'
PYREF
}

cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -n ${run:-} ]]; then
    printf '%s\n' "$rc" > "$run/exit-status"
    if ((rc)); then
      stage=$(failure_stage)
      printf 'FAIL\n' > "$run/$stage.status"
      printf 'FAILED or INCOMPLETE stage=%s exit=%s\n' "$stage" "$rc" >> "$log"
      banner "Qualification incomplete. Log: $log"
    fi
  fi
  exit "$rc"
}

enospc_at() {
  local seconds=$1 directory=$2
  shift 2
  if [[ -n ${MF_QUALIFICATION_ENOSPC_ROOT:-} ]]; then
    run_at "$seconds" "$directory" env MED_EX_ENOSPC_ROOT="$MF_QUALIFICATION_ENOSPC_ROOT" "$@"
  else
    run_at "$seconds" "$directory" bash "$fabric/ops/with_enospc_fixture.sh" "$run" "$@"
  fi
}

selected_checks() {
  local selected artifacts turnserver
  selected=$(jq -er '.selection.package' "$run/release-plan.json")
  artifacts=$(cat "$run/selected-artifacts-path")
  turnserver=${MF_QUALIFICATION_TURNSERVER:-}
  if jq -e '.inputs | index("browser")' "$run/release-plan.json" >/dev/null; then
    run_at 300 "$fabric/ops" npm ci --offline --ignore-scripts --no-audit --no-fund
  fi
  mapfile -t projects < <(python3 - "$run/release-plan.json" "$fabric/build_support/release_matrix.json" <<'PYPROJECTS'
import json,sys
p,m=(json.load(open(x)) for x in sys.argv[1:])
for project in dict.fromkeys(x for s in p['stages'] for x in m['qualification_host']['stages'][s]['projects']):print(project)
PYPROJECTS
)
  python3 - "$run/command-plan.json" "$fabric" "." "${projects[@]}" <<'PYCOMMANDS'
import hashlib,json,sys
from pathlib import Path
out,root,*projects=sys.argv[1:]
commands=[]
for project in projects:
 tasks=[('setup',['--locked']),('compile',[])] if project=='.' else [('setup',['--locked']),('quality',['--release'])]
 for task,flags in tasks:
  commands.append({'cwd':str(Path(root)/project),'command':['elixir',str(Path(root)/'build_support/run_project_qc.exs'),task,*flags]})
digest=lambda name:hashlib.sha256((Path(root)/name).read_bytes()).hexdigest()
Path(out).write_text(json.dumps({
 'schema':'medfabric.source_setup_plan.v1',
 'scope':'source setup and quality only; qualification.log records all executed commands',
 'driver_sha256':digest('ops/qualify_release_stages.sh'),
 'matrix_sha256':digest('build_support/release_matrix.json'),
 'commands':commands},indent=2)+'\n')
PYCOMMANDS
  phase_begin dependencies
  run_at 900 "$fabric" env MIX_ENV=dev elixir "$fabric/build_support/run_project_qc.exs" setup --locked
  run_at 900 "$fabric" env MIX_ENV=dev elixir "$fabric/build_support/run_project_qc.exs" compile
  for project in "${projects[@]}"; do
    run_at 1800 "$fabric/$project" env MIX_ENV=dev elixir "$fabric/build_support/run_project_qc.exs" setup --locked
  done
  phase_end
  if [[ $selected == mf_preview ]]; then
    for environment in dev test prod; do
      run_at 600 "$fabric/apps/preview" env MIX_ENV="$environment" bash "$fabric/build_support/prepare_srtp_input.sh" "$fabric/apps/preview" "$run/preview-source-srtp-$environment.json"
    done
  fi
  phase_begin static
  for project in "${projects[@]}"; do
    run_at 3600 "$fabric/$project" env MIX_ENV=dev elixir "$fabric/build_support/run_project_qc.exs" quality --release
  done
  phase_end
  phase_begin candidates
  source "$fabric/ops/detached_consumers.sh"
  mkdir -m 0700 -- "$run/installed"
  prepare_detached_consumers "$fabric" "$artifacts" "$run/consumers" "$run/installed"
  phase_end
  phase_begin slow
  case "$selected" in
    mf_exam)
      run_at 120 "$fabric" python3 ops/verify_asset_hashes.py
      run_at 600 "$fabric" node --test apps/exam/test/browser_acquisition_test.mjs apps/exam/test/browser_acquisition_recovery_test.mjs apps/exam/test/browser_device_monitor_test.mjs
      run_at 1800 "$fabric" ops/qc_services.sh run --keep-failure -- bash "$self" __fast_services "$run"
      run_at 6000 "$fabric" ops/qc_services.sh run --keep-failure -- bash "$self" __selected_exam "$run"
      ;;
    mf_handheld)
      run_at 1200 "$run/consumers/handheld" env MIX_ENV=prod mix run --no-start "$fabric/ops/installed_contracts.exs" handheld tests "$fabric"
      enospc_at 900 "$fabric/apps/handheld" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test test/spool_enospc_test.exs --include enospc
      enospc_at 900 "$run/consumers/handheld" env MIX_ENV=prod mix run --no-start "$fabric/ops/installed_contracts.exs" handheld enospc "$fabric"
      ;;
    mf_preview)
      run_at 900 "$fabric/apps/preview" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test test/feed_concurrency_test.exs
      run_at 900 "$fabric/apps/preview" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test test/peer_faults_test.exs
      run_at 600 "$fabric" node ops/browser/preview.mjs --project "$run/consumers/preview" --evidence "$run/preview-direct.json"
      relay=(python3 "$fabric/build_support/host_inputs.py" relay)
      [[ -z "$turnserver" ]] || relay+=(--turnserver "$turnserver")
      run_at 600 "$fabric" "${relay[@]}" -- node ops/browser/preview.mjs --project "$run/consumers/preview" --evidence "$run/preview-relay.json" --relay
      run_at 1800 "$fabric" bash build_support/check_srtp_source.sh "$run/consumers/preview" "$run/preview-private" "$run/preview-private-srtp.json"
      run_at 120 "$run/preview-private" env MIX_ENV=test mix run --no-start "$fabric/ops/installed_contracts.exs" preview
      run_at 600 "$fabric" node ops/browser/preview.mjs --project "$run/preview-private" --evidence "$run/preview-private-direct.json"
      run_at 600 "$fabric" "${relay[@]}" -- node ops/browser/preview.mjs --project "$run/preview-private" --evidence "$run/preview-private-relay.json" --relay
      ;;
  esac
  phase_end
  clean "$fabric"
  if [[ $(cat "$run/diagnostic") == true ]]; then printf 'diagnostic\n' > "$run/outcome"; else printf 'selected-package-qualification\n' > "$run/outcome"; fi
  banner "Selected package checks completed: $selected. Evidence: $run"
}

# Internal callbacks run only within this invocation's owned evidence directory.
# The signed registry/service wrappers supply the real isolated contexts.
internal=${1:-}
if [[ $internal == __* ]]; then
  [[ $# == 2 ]] || exit 2
  run=$(realpath -e -- "$2"); log="$run/qualification.log"
  [[ -d "$run" && -O "$run" && ! -L "$run" && -f "$run/owner" && ! -L "$run/owner" && -n ${MF_QUALIFICATION_OWNER_TOKEN:-} && $(cat "$run/owner") == "$MF_QUALIFICATION_OWNER_TOKEN" ]] || exit 2
  # Erlang service/registry wrappers need not inherit descriptor 3. Reopen the
  # still-running parent shell's original output, never its consolidated log.
  terminal=$(cat "$run/terminal-path")
  [[ $terminal =~ ^/proc/[1-9][0-9]*/fd/3$ && -w $terminal ]] || exit 2
  exec 3>>"$terminal"
  trap 'unexpected "$?" "$BASH_COMMAND" "$LINENO"' ERR
  stage=$(cat "$run/current-stage")
  if [[ -f "$run/expectations.json" ]]; then
    export MF_RELEASE_EXPECTATIONS="$run/expectations.json"
  else
    export MF_RELEASE_EXPECTATIONS="$run/approved-expectations.json"
  fi
  case "$internal" in
    __selected_source) selected_checks ;;
    __fast_services)
      # qc_services.sh proved SHOW data_directory belongs to its newly created cluster.
      [[ ${MF_SERVICE_STATE:-} == */fabric-qc-services.*/postgres && -d "$MF_SERVICE_STATE/pgdata" ]] || exit 2
      run_at 300 "$fabric/core/store" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test integration/postgres_test.exs
      ;;
    __browser_relay)
      [[ ${MF_SERVICE_STATE:-} == */fabric-qc-services.*/postgres && -d "$MF_SERVICE_STATE/pgdata" ]] || exit 2
      run_at 1200 "$fabric" ops/verify_browser.sh --release --installed-consumers "$run/native/consumers" --local-relay
      ;;
    __physical_exam)
      [[ ${MF_SERVICE_STATE:-} == */fabric-qc-services.*/postgres && -d "$MF_SERVICE_STATE/pgdata" ]] || exit 2
      run_at 1800 "$fabric/apps/exam" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test integration --include integration --exclude enospc
      enospc_at 900 "$fabric/apps/exam" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test integration/manifest_enospc_test.exs --include integration --include enospc
      ;;
    __selected_exam)
      [[ ${MF_SERVICE_STATE:-} == */fabric-qc-services.*/postgres && -d "$MF_SERVICE_STATE/pgdata" ]] || exit 2
      run_at 1800 "$fabric/apps/exam" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test integration --include integration --exclude enospc
      run_at 900 "$fabric/apps/exam" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test test/preview_gateway_concurrency_test.exs
      enospc_at 900 "$fabric/apps/exam" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test integration/manifest_enospc_test.exs --include integration --include enospc
      run_at 1800 "$fabric" ops/verify_browser.sh --release --installed-consumers "$run/consumers"
      ;;
    __rtc)
      # Regression qualification of RTC, including the normally excluded
      # TURN case, with a private loopback relay and one exact owned process.
      relay=(python3 "$fabric/build_support/host_inputs.py" relay)
      [[ -z "${MF_QUALIFICATION_TURNSERVER:-}" ]] || relay+=(--turnserver "$MF_QUALIFICATION_TURNSERVER")
      run_at 180 "$sdk/extensions/med_ex_rtc" "${relay[@]}" -- env MIX_ENV=test elixir "$sdk/build_support/run_project_qc.exs" native_test --only turn --include turn
      ;;
    __core_services)
      [[ ${MF_SERVICE_STATE:-} == */fabric-qc-services.*/postgres && -d "$MF_SERVICE_STATE/pgdata" ]] || exit 2
      [[ $(psql "$DATABASE_URL" -XAt -v ON_ERROR_STOP=1 -c 'SHOW data_directory') == "$MF_SERVICE_STATE/pgdata" ]] || exit 2
      # Create two new databases only in the cluster owned by qc_services. A
      # collision fails; neither this callback nor the core consumer drops data.
      for suffix in A B; do
        database="core_qualification_$(openssl rand -hex 12)"
        run_at 30 "$fabric" psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "CREATE DATABASE $database"
        url=$(python3 - "$DATABASE_URL" "$database" <<'PY'
from urllib.parse import urlsplit,urlunsplit
import sys
u=urlsplit(sys.argv[1]);assert u.hostname in ('localhost','127.0.0.1')
print(urlunsplit((u.scheme,u.netloc,'/'+sys.argv[2],u.query,u.fragment)))
PY
)
        printf -v "MF_CORE_DATABASE_URL_$suffix" '%s' "$url"
        printf -v "MF_CORE_DEPLOYMENT_UUID_$suffix" '%s' "$(python3 -c 'import uuid;print(uuid.uuid4())')"
        export "MF_CORE_DATABASE_URL_$suffix" "MF_CORE_DEPLOYMENT_UUID_$suffix"
      done
      export MF_CORE_FHIR_URL="$FHIR_BASE_URL" MF_QUALIFICATION_CORE_REFS="$run/core-refs.json"
      run_at 300 "$fabric/core/interop" env MIX_ENV=test mix deps.get --check-locked
      run_at 120 "$fabric/core/interop" env MIX_ENV=test mix run --no-start -e '
        Code.require_file("../../ops/lab_fhir.exs")
        {:ok, _} = Application.ensure_all_started(:req)
        id = "qualification-core-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
        {:ok, refs} = MedFabric.LabFHIR.seed_exam(id, base_url: System.fetch_env!("MF_CORE_FHIR_URL"))
        File.write!(System.fetch_env!("MF_QUALIFICATION_CORE_REFS"), JSON.encode_to_iodata!(refs), [:exclusive])
      '
      export MF_CORE_PATIENT_REF MF_CORE_ENCOUNTER_REF
      MF_CORE_PATIENT_REF=$(jq -er .patient_ref "$run/core-refs.json")
      MF_CORE_ENCOUNTER_REF=$(jq -er .encounter_ref "$run/core-refs.json")
      run_at 1500 "$fabric" ops/qualify_core_host.sh
      ;;
    *) exit 2 ;;
  esac
  exit 0
fi

[[ ${1:-} == run && $# -ge 2 ]] || { echo 'Use ops/qualify_release.sh' >&2; exit 2; }
run=$(realpath -e -- "$2")
shift 2
[[ "$fabric" == "$run/worktrees/med_fabric" &&
   ( -z "$sdk" || "$sdk" == "$run/worktrees/med_ex" ) &&
   -d "$run" && -O "$run" && ! -L "$run" &&
   -f "$run/owner" && ! -L "$run/owner" && -n ${MF_QUALIFICATION_OWNER_TOKEN:-} &&
   $(cat "$run/owner") == "$MF_QUALIFICATION_OWNER_TOKEN" ]] || { echo 'Use ops/qualify_release.sh' >&2; exit 2; }

from=prerequisites diagnostic=false fix_format=false preflight=false candidates= volume= artifacts= released= turnserver= gate=
while (($#)); do
  case "$1" in
    --preflight) preflight=true; diagnostic=true; shift ;;
    --fix-format) fix_format=true; diagnostic=true; shift ;;
    --from|--candidates|--volume|--artifacts|--released|--turnserver|--gate)
      (($# >= 2)) || fail "Missing value for $1"
      case "$1" in
        --from) from=$2; diagnostic=true ;;
        --candidates) candidates=$2 ;;
        --volume) volume=$2 ;;
        --artifacts) artifacts=$2 ;;
        --released) released=$2 ;;
        --turnserver) turnserver=$2 ;;
        --gate) gate=$2 ;;
      esac
      shift 2
      ;;
    *) fail "Unknown option: $1" ;;
  esac
done
start=-1
for i in "${!stages[@]}"; do [[ ${stages[i]} != "$from" ]] || start=$i; done
((start >= 0)) || fail "Unknown stage: $from"
if $fix_format && ((start > 2)); then fail '--fix-format must include the static stage'; fi
exec 3>&1
log="$run/qualification.log"
trap cleanup EXIT
trap 'unexpected "$?" "$BASH_COMMAND" "$LINENO"' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
printf '/proc/%s/fd/3\n' "$$" > "$run/terminal-path"
cp -- "$self" "$run/qualification-driver.sh"
sha256sum "$run/qualification-driver.sh" >> "$log"
printf '%s\n' "$start" > "$run/start-index"
phase_begin inputs
selection=$(jq -er '.selection.all | if type == "boolean" then tostring else error("Expected boolean selection") end' "$run/release-plan.json")
if [[ "$selection" != true ]]; then
  selected=$(jq -er '.selection.package' "$run/release-plan.json")
  [[ -n "$artifacts" ]] || fail 'Selected release needs --artifacts; build exact archives and genuine locks first'
  artifacts=$(realpath -e -- "$artifacts")
  [[ -f "$run/approved-expectations.json" ]] || fail 'Selected release needs independently resolved --expectations'
  python3 - "$run/release-plan.json" "$run/approved-expectations.json" "$run/source-repositories.json" "$run/sdk-proof.json" "$artifacts" <<'PYSELECT'
import hashlib,json,subprocess,sys
from pathlib import Path
plan,expected,repos=(json.load(open(p)) for p in sys.argv[1:4])
if any(n.startswith('med_ex') and e['origin']=='candidate' for n,e in expected['packages'].items()):
 assert Path(sys.argv[4]).is_file(), 'Supply completed exact SDK source proof via --sdk-evidence'
 proof=json.load(open(sys.argv[4]))
 assert proof['schema']=='medex.sdk_source_proof.v1'
 assert proof['expected_keys']==[n for n in plan['expected_keys'] if n.startswith('med_ex')]
 assert proof['gate_receipts'], 'SDK source proof must identify successful gate receipts'
 assert proof['sdk_source_revision']==subprocess.check_output(['git','-C',repos['med_ex'],'rev-parse','HEAD'],text=True).strip()
 assert proof['manifest_sha256']==hashlib.sha256(Path(sys.argv[5]).read_bytes()).hexdigest(), 'Manifest changed after SDK source proof'
 assert proof['expectations_sha256']==hashlib.sha256(Path(sys.argv[2]).read_bytes()).hexdigest(), 'Expectations changed after SDK source proof'
assert expected['expected_keys']==plan['expected_keys']
assert expected['selection']==dict(plan['selection'],repository='med_fabric')
for name,item in expected['packages'].items():
 if item['origin']=='candidate':
  owner=plan['packages'][name]['repository']
  assert owner in repos, 'A candidate dependency needs its source proof checkout'
  assert subprocess.check_output(['git','-C',repos[owner],'rev-parse','HEAD'],text=True).strip()==item['source_revision']
PYSELECT
  run_at 120 "$fabric" elixir ops/detached_artifacts.exs inputs build_support/release_matrix.json "$artifacts" "$run/approved-expectations.json" "$run/verified-inputs.json"
  export MF_RELEASE_EXPECTATIONS="$run/approved-expectations.json"
  printf '%s\n' "$artifacts" > "$run/selected-artifacts-path"
  printf '%s\n' "$diagnostic" > "$run/diagnostic"
  python3 - "$run/release-plan.json" "$fabric/build_support/release_matrix.json" "$fabric" "$run/registry-locks.json" <<'PYLOCKS'
import json,sys
from pathlib import Path
p,m=(json.load(open(x)) for x in sys.argv[1:3]);root=Path(sys.argv[3])
projects=['.','tools/maintainer']+[x for stage in p['stages'] for x in m['qualification_host']['stages'][stage]['projects']]
locks=[str(root/project/'mix.lock') for project in dict.fromkeys(projects)]
assert all(Path(x).is_file() and not Path(x).is_symlink() for x in locks)
Path(sys.argv[4]).write_text(json.dumps(locks,indent=2)+'\n')
PYLOCKS
  run_at 14400 "$fabric" elixir ops/detached_artifacts.exs with_registry \
    build_support/release_matrix.json "$artifacts" "$run/approved-expectations.json" \
    "$run/selected-registry" "$run/registry-locks.json" -- bash "$self" __selected_source "$run"
  exit 0
fi
[[ -n "$sdk" ]] || fail 'The integrated lane requires the selected SDK source checkout'
if [[ -f "$run/approved-expectations.json" ]]; then
  cp -- "$run/approved-expectations.json" "$run/expectations.json"
else
  run_at 60 "$fabric" elixir ops/detached_artifacts.exs expectations build_support/release_matrix.json \
    "$run/release-plan.json" "$run/source-repositories.json" "${released:--}" "$run/expectations.json"
fi
export MF_RELEASE_EXPECTATIONS="$run/expectations.json"
phase_begin prerequisites
clean "$sdk"; clean "$fabric"
run_at 300 "$sdk" build_support/qualify_projects.sh sdk --checks-only
run_at 300 "$fabric" "$sdk/build_support/qualify_projects.sh" fabric --checks-only
run_at 60 "$sdk" python3 qualification/generate_vectors.py --check
run_at 60 "$sdk" python3 qualification/test_verify_artifact.py
run_at 60 "$sdk" node --test qualification/golden_vectors_test.mjs
run_at 300 "$fabric" python3 -m unittest discover -s ops -p '*_test.py'
run_at 60 "$fabric" node --test ops/handheld/media_oracle_test.mjs
phase_end
phase_begin dependencies
# Default locks are never repurposed by toggling a selector in this worktree.
# Each selected/default app leaf materializes its own context and build root.
run_at 1800 "$sdk" mix setup --locked
run_at 1800 "$fabric" mix setup --project . --locked
run_at 300 "$fabric/ops" npm ci --offline --ignore-scripts --no-audit --no-fund
sha256sum "$fabric/ops/package-lock.json" | cut -d' ' -f1 > "$fabric/ops/node_modules/.fabric-lock-sha256"
run_at 60 "$fabric" bash ops/qc_preflight.sh browser
phase_end
if [[ -z $volume ]]; then volume="$run/soak-volume"; mkdir -p -m 0700 "$volume"; fi
volume=$(realpath -e -- "$volume")
printf '%s\n' "$volume" > "$run/volume-path"
candidates=$(realpath -m -- "${candidates:-$run/candidates}")
printf '%s\n' "$candidates" > "$run/candidates-path"
phase_begin candidates
candidate_args=(--selection "$run/release-plan.json" --expectations "$run/expectations.json" --fabric "$fabric")
[[ -z "$released" ]] || candidate_args+=(--released "$released")
if [[ ! -f "$candidates/upstream-locks.sha256" ]]; then
  run_at 3600 "$sdk" build_support/prepare_candidates.sh sync "$candidates" "${candidate_args[@]}"
fi
clean "$sdk"; clean "$fabric"
run_at 60 "$sdk" build_support/prepare_candidates.sh verify-locks "$candidates" "${candidate_args[@]}"
if [[ ! -f "$candidates/candidate-inputs.json" ]]; then
  run_at 5400 "$sdk" build_support/prepare_candidates.sh build "$candidates" "${candidate_args[@]}"
fi
check_candidate_revisions
phase_end
phase_begin leaves
runner=("$sdk/build_support/qualify_ecosystem.sh")
if [[ -f "$run/gates/runner-options.json" ]]; then runner+=(resume); else runner+=(full); fi
runner+=(--repos "$run/worktrees" --evidence "$run/gates" --artifacts "$candidates/candidate-inputs.json"
  --expectations "$run/expectations.json" --volume "$volume" --keep-failure)
[[ -z ${MF_QUALIFICATION_ENOSPC_ROOT:-} ]] || runner+=(--enospc-root "$MF_QUALIFICATION_ENOSPC_ROOT")
[[ -z $turnserver ]] || runner+=(--turnserver "$turnserver")
[[ -z $gate ]] || runner+=(--gate "$gate")
# The SDK owns all per-leaf dependencies, receipts, attempts and resume. Every
# installed leaf starts a new signed registry and new disposable consumers.
run_at 86400 "$sdk" "${runner[@]}"
phase_end
clean "$sdk"; clean "$fabric"
if [[ -n $gate ]] || "$diagnostic"; then
  printf 'diagnostic-selected-leaf\n' > "$run/outcome"
  banner "Selected leaf completed. Resume without --gate to verify the entire closure."
else
  jq -e '.schema == "medfabric.ecosystem_verdict.v1" and .mode == "full" and .verdict == "passed"' \
    "$run/gates/ecosystem-verdict.json" >/dev/null
  printf 'complete-software-qualification\n' > "$run/outcome"
  banner 'PASS: exact-source six-package software qualification; all required leaf receipts verified.'
fi
banner "Evidence: $run"
