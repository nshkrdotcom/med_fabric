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

select_sources() {
  [[ ! -e "$fabric/.mix_sources.json" && ! -L "$fabric/.mix_sources.json" ]] || fail 'Unexpected source selector in the qualification worktree'
  python3 - "$sdk" "$fabric/.mix_sources.json" <<'PY'
import json,sys
from pathlib import Path
sdk=Path(sys.argv[1]); destination=Path(sys.argv[2])
with destination.open('x') as output:
 json.dump({name:{'path':str(sdk if name=='med_ex' else sdk/'extensions'/name)} for name in ['med_ex','med_ex_opus','med_ex_rtc']},output,sort_keys=True)
 output.write('\n')
PY
  selector_hash=$(sha256sum "$fabric/.mix_sources.json" | cut -d' ' -f1)
}
clear_sources() {
  if [[ -n ${selector_hash:-} ]]; then
    [[ -f "$fabric/.mix_sources.json" && ! -L "$fabric/.mix_sources.json" && $(sha256sum "$fabric/.mix_sources.json" | cut -d' ' -f1) == "$selector_hash" ]] || fail 'Qualification selector changed; refuse cleanup'
    rm -- "$fabric/.mix_sources.json"
    selector_hash=
  fi
}
cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -n ${selector_hash:-} ]]; then clear_sources || rc=1; fi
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
    __registry)
      candidates=$(cat "$run/candidates-path"); volume=$(cat "$run/volume-path")
      start=$(cat "$run/start-index")
      manifest="$candidates/candidate-inputs.json"
      if ((start <= 4)); then
        run_at 1200 "$sdk" bash "$sdk/qualification/check_installed.sh" "$run/sdk-installed" "$manifest"
        # Validate actual artifacts emitted by the installed standalone consumer.
        run_at 120 "$sdk" python3 "$sdk/qualification/verify_outputs.py" "$run/sdk-installed/output"
        phase_end
      fi
      phase_begin slow
      # The existing optimized matrix includes real provider startup timeouts
      # and release extras. Keep that complete, deduplicated matrix in the final
      # phase rather than running its slow cases again in ordinary source tests.
      run_at 5400 "$sdk" build_support/check_consumers.sh --optimized --evidence "$run/sdk-consumer-matrix"
      run_at 5400 "$fabric" "$sdk/build_support/qualify_sources.sh" "$sdk" "$run/fabric-source-lanes" local
      # Earlier source checks used selector-specific dependency roots. These
      # integration and browser checks use the committed default locks.
      for project in apps/exam apps/preview core/store core/interop; do
        run_at 300 "$fabric/$project" env MIX_ENV=test mix deps.get --check-locked
      done
      run_at 600 "$fabric/apps/preview" env MIX_ENV=test bash "$fabric/build_support/prepare_srtp_input.sh" "$fabric/apps/preview" "$run/preview-registry-srtp-test.json"
      # Evidence-gated SDK characterizations and promoted Fabric concurrency suites.
      run_at 600 "$sdk/extensions/med_ex_opus" env MIX_ENV=test elixir "$sdk/build_support/run_project_qc.exs" native_test test/characterization/port_submit.exs
      run_at 600 "$sdk/extensions/med_ex_rtc" env MIX_ENV=test elixir "$sdk/build_support/run_project_qc.exs" native_test test/characterization/lifecycle_faults.exs
      run_at 900 "$fabric/apps/preview" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test test/feed_concurrency_test.exs
      run_at 900 "$fabric/apps/preview" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test test/peer_faults_test.exs
      run_at 900 "$fabric/apps/exam" env MIX_ENV=test elixir "$fabric/build_support/run_project_qc.exs" native_test test/preview_gateway_concurrency_test.exs
      # All remaining fault/integration/native work is deliberately sequential.
      run_at 600 "$sdk" python3 qualification/check_ordering_model.py
      enospc_at 600 "$sdk" env MIX_ENV=test elixir build_support/run_project_qc.exs native_test core/med_capture/test/storage_enospc_test.exs --include enospc
      run_at 180 "$sdk" bash "$self" __rtc "$run"
      run_at 1800 "$fabric" ops/qc_services.sh run --keep-failure -- bash "$self" __core_services "$run"
      run_at 5400 "$fabric" ops/qc_native.sh --suite all --preview isolated --artifacts "$manifest" --evidence "$run/native" --keep-failure
      # All already-installed roles and real services were exercised by suite all;
      # its exact report verifier fails on omitted mandatory scenarios.
      run_at 30 "$fabric" jq -e --slurpfile expected "$run/native/installed/artifacts.json" -f ops/verify_native_report.jq "$run/native/native.json"
      run_at 3000 "$fabric" ops/qc_services.sh run --keep-failure -- bash "$self" __physical_exam "$run"
      enospc_at 900 "$run/native/consumers/handheld" env MIX_ENV=prod mix run --no-start "$fabric/ops/installed_contracts.exs" handheld enospc "$fabric"
      run_at 600 "$fabric" node ops/browser/preview.mjs --project "$run/native/consumers/preview" --evidence "$run/preview-direct.json"
      static_relay=(python3 "$fabric/build_support/host_inputs.py" relay --mode static)
      [[ -z "${MF_QUALIFICATION_TURNSERVER:-}" ]] || static_relay+=(--turnserver "$MF_QUALIFICATION_TURNSERVER")
      run_at 600 "$fabric" "${static_relay[@]}" -- node ops/browser/preview.mjs --project "$run/native/consumers/preview" --evidence "$run/preview-relay.json" --relay
      run_at 1800 "$fabric" bash build_support/check_srtp_source.sh "$run/native/consumers/preview" "$run/preview-private" "$run/preview-private-srtp.json"
      run_at 600 "$fabric" node ops/browser/preview.mjs --project "$run/preview-private" --evidence "$run/preview-private-direct.json"
      run_at 600 "$fabric" "${static_relay[@]}" -- node ops/browser/preview.mjs --project "$run/preview-private" --evidence "$run/preview-private-relay.json" --relay
      relay=(python3 "$fabric/build_support/host_inputs.py" relay --mode rest)
      [[ -z "${MF_QUALIFICATION_TURNSERVER:-}" ]] || relay+=(--turnserver "$MF_QUALIFICATION_TURNSERVER")
      run_at 1800 "$fabric" "${relay[@]}" -- ops/qc_services.sh run --keep-failure -- bash "$self" __browser_relay "$run"
      run_at 5400 "$fabric" ops/qc_native.sh --suite soak --seconds 1740 --preview off --volume "$volume" --artifacts "$manifest" --evidence "$run/soak-off" --keep-failure
      run_at 30 "$fabric" jq -e --slurpfile expected "$run/soak-off/installed/artifacts.json" --arg preview off -f ops/verify_soak_report.jq "$run/soak-off/native.json"
      run_at 5400 "$fabric" ops/qc_native.sh --suite soak --seconds 1740 --preview isolated --volume "$volume" --artifacts "$manifest" --evidence "$run/soak-isolated" --keep-failure
      run_at 30 "$fabric" jq -e --slurpfile expected "$run/soak-isolated/installed/artifacts.json" --arg preview isolated -f ops/verify_soak_report.jq "$run/soak-isolated/native.json"
      phase_end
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

from=prerequisites diagnostic=false fix_format=false preflight=false candidates= volume= artifacts= released= turnserver=
while (($#)); do
  case "$1" in
    --preflight) preflight=true; diagnostic=true; shift ;;
    --fix-format) fix_format=true; diagnostic=true; shift ;;
    --from|--candidates|--volume|--artifacts|--released|--turnserver)
      (($# >= 2)) || fail "Missing value for $1"
      case "$1" in
        --from) from=$2; diagnostic=true ;;
        --candidates) candidates=$2 ;;
        --volume) volume=$2 ;;
        --artifacts) artifacts=$2 ;;
        --released) released=$2 ;;
        --turnserver) turnserver=$2 ;;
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
selector_hash=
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
phase_begin host-preflight

# Keep development targets out of the run. The service tools supply new
# connections only inside their private callbacks.
unset DATABASE_URL FHIR_BASE_URL PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER \
  PGPASSWORD PGPASSFILE PGSERVICE PGSERVICEFILE PGOPTIONS \
  MF_SERVICE_STATE MF_EXAM_CONFIG MF_PREVIEW_CONFIG \
  MF_CORE_DATABASE_URL_A MF_CORE_DATABASE_URL_B \
  MIX_ENV MIX_TARGET MIX_EXS MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE
[[ ! -e /etc/med_fabric/exam.json && ! -L /etc/med_fabric/exam.json ]] || fail 'Use an isolated qualification host without production Exam configuration'
[[ ! -e "$fabric/.mix_sources.json" && ! -L "$fabric/.mix_sources.json" ]] || fail 'Existing source selector is not a release context'
if [[ -z $volume ]]; then
  volume="$run/soak-volume"
  mkdir -m 0700 -- "$volume"
fi
volume=$(realpath -e -- "$volume") || fail "Soak volume does not exist: $volume"
printf '%s\n' "$volume" > "$run/volume-path"
candidates=$(realpath -m -- "${candidates:-$run/candidates}")
case "$candidates/" in "$run/worktrees/"*) fail 'Candidate evidence must be outside worktrees';; esac
printf '%s\n' "$candidates" > "$run/candidates-path"
clean "$sdk"; clean "$fabric"
if ! $preflight && { ((start > 4)) || [[ -e "$candidates/candidate-inputs.json" ]]; }; then
  check_candidate_revisions
fi

export MEDEX_RECEIPT_VECTORS="$sdk/core/med_core/test/fixtures/receipt_vectors_v3.json"
export ERL_FLAGS="${ERL_FLAGS:-+S 4:4 +SDcpu 2 +SDio 2}"
export MF_QC_REQUIRE_READY_BROWSER=1
export MF_QUALIFICATION_TURNSERVER="$turnserver"
# Locked npm restoration is an explicit build step, never preflight provisioning.
run_at 300 "$fabric/ops" npm ci --offline --ignore-scripts --no-audit --no-fund
sha256sum "$fabric/ops/package-lock.json" | cut -d' ' -f1 > "$fabric/ops/node_modules/.fabric-lock-sha256"
run_at 60 "$fabric" bash ops/qc_preflight.sh browser
phase_end
if $preflight; then
  banner "Host preflight passed. Evidence: $run"
  exit 0
fi
$diagnostic && banner 'DIAGNOSTIC ONLY: this invocation cannot establish complete qualification'
if ((start <= 0)); then
  phase_begin prerequisites
  run_at 300 "$sdk" build_support/qualify_projects.sh sdk --checks-only
  run_at 300 "$fabric" "$sdk/build_support/qualify_projects.sh" fabric --checks-only
  run_at 60 "$sdk" python3 qualification/test_verify_artifact.py
  run_at 60 "$sdk" node --test qualification/golden_vectors_test.mjs
  run_at 60 "$fabric" python3 ops/verify_asset_hashes.py
  # Build the real pinned native provider and run its actual protocol oracle.
  run_at 600 "$sdk/extensions/med_ex_opus" env MIX_APP_PATH="$run/opus-native" make
  run_at 120 "$sdk/extensions/med_ex_opus" python3 test/native_protocol_test.py "$run/opus-native/priv/opus_encoder"
  run_at 60 "$fabric" python3 - "$sdk" "$fabric" <<'PY'
from pathlib import Path
import subprocess,sys
for root in map(Path,sys.argv[1:]):
 for path in root.rglob('*.sh'):
  if not any(p in path.parts for p in ('.git','deps','_build','node_modules')):
   subprocess.run(['bash','-n',str(path)],check=True)
PY
  phase_end
fi

sdk_apps=(. extensions/med_ex_opus extensions/med_ex_rtc)
fabric_apps=(core/domain core/store core/interop apps/exam apps/handheld apps/preview)
if ((start <= 3)); then select_sources; fi
if ((start <= 1)); then
  phase_begin dependencies
else
  phase_begin diagnostic-setup
fi
# Resumed diagnostics get fresh worktrees too. Restore their dependencies
# rather than relying on caches from a previous checkout.
run_at 1800 "$sdk" mix setup
if ((start <= 3)); then
  run_at 1800 "$fabric" mix setup
else
  run_at 600 "$fabric" mix setup --project . --locked
fi
if ((start >= 2 && start <= 4)); then phase_end; fi
# Fresh diagnostic worktrees have no native caches either. Static/fast resumes
# must seed every environment before any compile or implicit test/docs compile.
if ((start <= 3)); then
  for environment in dev test prod; do
    run_at 600 "$sdk/extensions/med_ex_rtc" env MIX_ENV="$environment" bash "$sdk/build_support/prepare_srtp_input.sh" "$sdk/extensions/med_ex_rtc" "$run/sdk-source-srtp-$environment.json"
    run_at 600 "$fabric/apps/preview" env MIX_ENV="$environment" bash "$fabric/build_support/prepare_srtp_input.sh" "$fabric/apps/preview" "$run/fabric-source-srtp-$environment.json"
  done
fi
if ((start <= 1)); then
  for environment in dev test prod; do
    for project in "${sdk_apps[@]}"; do run_at 900 "$sdk/$project" env MIX_ENV="$environment" elixir "$sdk/build_support/run_project_qc.exs" compile; done
    for project in "${fabric_apps[@]}"; do run_at 900 "$fabric/$project" env MIX_ENV="$environment" elixir "$fabric/build_support/run_project_qc.exs" compile; done
  done
  for project in core/med_core core/med_capture; do run_at 600 "$sdk/$project" env MIX_ENV=test elixir "$sdk/build_support/run_project_qc.exs" compile; done
  for repo in "$sdk" "$fabric"; do run_at 600 "$repo/tools/maintainer" env MIX_ENV=dev elixir "$repo/build_support/run_project_qc.exs" compile; done
  phase_end
fi
if ((start <= 2)); then
  phase_begin static
  if $fix_format; then
    for repo in "$sdk" "$fabric"; do
      if [[ "$repo" == "$sdk" ]]; then projects=("${sdk_apps[@]}"); else projects=(. "${fabric_apps[@]}"); fi
      for project in "${projects[@]}"; do
        run_at 300 "$repo/$project" env MIX_ENV=dev elixir "$repo/build_support/run_project_qc.exs" format --fix
      done
    done
  fi
  for repo in "$sdk" "$fabric"; do
    if [[ "$repo" == "$sdk" ]]; then projects=("${sdk_apps[@]}"); else projects=(. "${fabric_apps[@]}"); fi
    for project in "${projects[@]}"; do
      run_at 300 "$repo/$project" env MIX_ENV=dev elixir "$repo/build_support/run_project_qc.exs" format
    done
    run_at 600 "$repo" mix credo
    run_at 1800 "$repo" mix dialyzer
    run_at 600 "$repo" mix docs
  done
  if ((start == 2)); then
    run_at 900 "$sdk" env MIX_ENV=test elixir build_support/run_project_qc.exs compile
    for project in core/med_core core/med_capture; do run_at 600 "$sdk/$project" env MIX_ENV=test elixir "$sdk/build_support/run_project_qc.exs" compile; done
  fi
  run_at 600 "$sdk" env MIX_ENV=test mix run --no-start --no-compile build_support/check_architecture.exs
  phase_end
fi
if ((start <= 3)); then
  phase_begin fast
  for repo in "$sdk" "$fabric"; do
    if [[ $repo == "$sdk" ]]; then projects=("${sdk_apps[@]}"); else projects=("${fabric_apps[@]}"); fi
    for project in "${projects[@]}"; do
      run_at 600 "$repo/$project" env MIX_ENV=test elixir "$repo/build_support/run_project_qc.exs" native_test --exclude enospc --exclude startup_deadline --exclude turn
    done
    run_at 300 "$repo" env MIX_ENV=dev elixir "$repo/build_support/run_project_qc.exs" tooling_test
  done
  run_at 900 "$fabric" ops/qc_services.sh run --keep-failure -- bash "$self" __fast_services "$run"
  phase_end
fi
clear_sources
if ((start <= 4)); then phase_begin candidates; fi
clean "$sdk"; clean "$fabric"
candidate_args=(--selection "$run/release-plan.json" --expectations "$run/expectations.json" --fabric "$fabric")
[[ -z "$released" ]] || candidate_args+=(--released "$released")
if ((start <= 4)); then
  if [[ ! -f "$candidates/upstream-locks.sha256" ]]; then
    run_at 3600 "$sdk" build_support/prepare_candidates.sh sync "$candidates" "${candidate_args[@]}"
  fi
  if [[ -n $(git -C "$fabric" status --porcelain) ]]; then
    banner "Candidate locks changed. Review $run/med_fabric.patch and commit genuine locks before rerunning."
    fail 'Lock synchronization needs review; qualification remains incomplete'
  fi
  run_at 30 "$sdk" build_support/prepare_candidates.sh verify-locks "$candidates" "${candidate_args[@]}"
  if [[ ! -f "$candidates/candidate-inputs.json" ]]; then
    run_at 3600 "$sdk" build_support/prepare_candidates.sh build "$candidates" "${candidate_args[@]}"
  fi
fi

check_candidate_revisions
if ((start > 4)); then phase_end; fi
# Retained archives do not materialize the prepared and tracked SDK source
# transports in this run's fresh worktree.
if [[ ! -f "$sdk/.weld/v2/current/med_ex" ]]; then
  run_at 3600 "$sdk" build_support/prepare_qualification.sh "$run/sdk-matrix-prepared"
fi
# One live signed registry covers installed S9 and every final native/soak gate.
run_at 36000 "$sdk" build_support/check_consumers.sh --registry --registry-manifest "$candidates/candidate-inputs.json" --registry-expectations "$run/expectations.json" --registry-lock "$fabric/core/store/mix.lock" --registry-lock "$fabric/core/interop/mix.lock" --evidence "$run/installed-registry" -- bash "$self" __registry "$run"
clean "$sdk"; clean "$fabric"
if $diagnostic; then
  printf 'diagnostic\n' > "$run/outcome"
  banner 'Selected checks passed. DIAGNOSTIC ONLY; run the default command from the beginning for complete qualification.'
else
  for stage in "${stages[@]}"; do [[ -f "$run/$stage.status" && $(cat "$run/$stage.status") == PASS ]] || fail "Mandatory stage incomplete: $stage"; done
  printf 'complete-software-qualification\n' > "$run/outcome"
  banner 'PASS: complete software qualification of these exact source/candidate bytes.'
  banner 'Physical power-loss, named-device, deployment/security and clinical qualification are separate; no release has been published.'
fi
banner "Evidence: $run"
