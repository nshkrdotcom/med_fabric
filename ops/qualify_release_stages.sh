#!/usr/bin/env bash
# Release stages. Run through ops/qualify_medex_0_5_fabric_0_4.sh in isolated worktrees.
# Reuses the repository QC, candidate, service, archive and native runners.
set -Eeuo pipefail
umask 077
export PYTHONDONTWRITEBYTECODE=1
fabric=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
sdk=$(cd "$fabric/../med_ex" && pwd -P)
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
  local manifest="$candidates/candidate-inputs.json"
  [[ -f "$manifest" && ! -L "$manifest" ]] || fail 'Use --from candidates to build the six release archives before resuming slow.'
  jq -e --arg sdk "$(git -C "$sdk" rev-parse HEAD)" --arg fabric "$(git -C "$fabric" rev-parse HEAD)" '
    .schema == "medfabric.detached_inputs.v2" and .registry == "candidate" and
    (.packages | keys == ["med_ex","med_ex_opus","med_ex_rtc","mf_exam","mf_handheld","mf_preview"] and
      all(to_entries[]; .value.source_revision == (if .key | startswith("med_ex") then $sdk else $fabric end)))
  ' "$manifest" >/dev/null || fail 'Candidate manifest must match both current release commits. Rebuild with --from candidates and omit --candidates.'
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
  case "$internal" in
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
      # All remaining fault/integration/native work is deliberately sequential.
      run_at 600 "$sdk" python3 qualification/check_ordering_model.py
      run_at 600 "$sdk" bash "$fabric/ops/with_enospc_fixture.sh" "$run" \
        env MIX_ENV=test elixir build_support/run_project_qc.exs native_test core/med_capture/test/storage_enospc_test.exs --include enospc
      run_at 180 "$sdk" bash "$self" __rtc "$run"
      run_at 1800 "$fabric" ops/qc_services.sh run --keep-failure -- bash "$self" __core_services "$run"
      run_at 5400 "$fabric" ops/qc_native.sh --suite all --preview isolated --artifacts "$manifest" --evidence "$run/native" --keep-failure
      # All already-installed roles and real services were exercised by suite all;
      # its exact report verifier fails on omitted mandatory scenarios.
      run_at 30 "$fabric" jq -e -f ops/verify_native_report.jq "$run/native/native.json"
      run_at 5400 "$fabric" ops/qc_native.sh --suite soak --seconds 1740 --preview off --volume "$volume" --artifacts "$manifest" --evidence "$run/soak-off" --keep-failure
      run_at 30 "$fabric" jq -e --arg preview off -f ops/verify_soak_report.jq "$run/soak-off/native.json"
      run_at 5400 "$fabric" ops/qc_native.sh --suite soak --seconds 1740 --preview isolated --volume "$volume" --artifacts "$manifest" --evidence "$run/soak-isolated" --keep-failure
      run_at 30 "$fabric" jq -e --arg preview isolated -f ops/verify_soak_report.jq "$run/soak-isolated/native.json"
      phase_end
      ;;
    __rtc)
      # Regression qualification of unchanged RTC, including the normally excluded
      # TURN case, with a private loopback relay and one exact owned process.
      port=$(python3 - <<'PY'
import socket
with socket.socket() as s:
 s.bind(('127.0.0.1',0));print(s.getsockname()[1])
PY
)
      credential=$(openssl rand -hex 24)
      turnserver -n --no-cli --no-tls --no-dtls --listening-ip=127.0.0.1 --relay-ip=127.0.0.1 \
        --listening-port="$port" --min-port=49152 --max-port=49252 --allow-loopback-peers \
        --fingerprint --lt-cred-mech --realm=release-qualification --user="qualification:$credential" &
      relay=$!
      trap 'status=$?; trap - EXIT; kill -TERM "$relay" 2>/dev/null || true; wait "$relay" 2>/dev/null || true; exit "$status"' EXIT
      export MED_EX_RTC_TURN_URL="turn:127.0.0.1:$port?transport=udp"
      export MED_EX_RTC_TURN_USERNAME=qualification MED_EX_RTC_TURN_CREDENTIAL="$credential"
      run_at 15 "$sdk" python3 - "$port" "$relay" <<'PY'
import os,socket,sys,time
port,pid=map(int,sys.argv[1:]); deadline=time.monotonic()+10
while time.monotonic()<deadline:
 os.kill(pid,0)
 try:
  with socket.create_connection(('127.0.0.1',port),timeout=.25): break
 except OSError: time.sleep(.1)
else: raise SystemExit('Private TURN listener did not become ready')
PY
      run_at 150 "$sdk/extensions/med_ex_rtc" env MIX_ENV=test elixir "$sdk/build_support/run_project_qc.exs" native_test --only turn --include turn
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

[[ ${1:-} == run && $# -ge 2 ]] || { echo 'Use ops/qualify_medex_0_5_fabric_0_4.sh' >&2; exit 2; }
run=$(realpath -e -- "$2")
shift 2
[[ "$fabric" == "$run/worktrees/med_fabric" && "$sdk" == "$run/worktrees/med_ex" &&
   -d "$run" && -O "$run" && ! -L "$run" &&
   -f "$run/owner" && ! -L "$run/owner" && -n ${MF_QUALIFICATION_OWNER_TOKEN:-} &&
   $(cat "$run/owner") == "$MF_QUALIFICATION_OWNER_TOKEN" ]] || { echo 'Use ops/qualify_medex_0_5_fabric_0_4.sh' >&2; exit 2; }

from=prerequisites diagnostic=false fix_format=false preflight=false candidates= volume=
while (($#)); do
  case "$1" in
    --preflight) preflight=true; diagnostic=true; shift ;;
    --fix-format) fix_format=true; diagnostic=true; shift ;;
    --from|--candidates|--volume)
      (($# >= 2)) || fail "Missing value for $1"
      case "$1" in
        --from) from=$2; diagnostic=true ;;
        --candidates) candidates=$2 ;;
        --volume) volume=$2 ;;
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

for command in git sha256sum timeout openssl npm node erl elixir python3; do
  command -v "$command" >> "$log" ||
    fail "Missing $command. Provide it on PATH. See the launcher's --help for host and toolchain requirements."
done
export MEDEX_RECEIPT_VECTORS="$sdk/core/med_core/test/fixtures/receipt_vectors_v3.json"
export ERL_FLAGS="${ERL_FLAGS:-+S 4:4 +SDcpu 2 +SDio 2}"
export MF_QC_REQUIRE_READY_BROWSER=1

run_at 60 "$fabric" python3 - "$sdk" "$fabric" <<'PYHOST'
from pathlib import Path
import ctypes
import ctypes.util
import json
import subprocess
import sys

sdk, fabric = map(Path, sys.argv[1:])

def check(condition, message):
    if not condition:
        raise SystemExit(message)

def call(*args):
    return subprocess.check_output(args, text=True).strip()

packages = {
    "med_ex": ("med_ex", ".", "0.5.0"),
    "med_ex_opus": ("med_ex", "extensions/med_ex_opus", "0.4.0"),
    "med_ex_rtc": ("med_ex", "extensions/med_ex_rtc", "0.3.0"),
    "mf_exam": ("med_fabric", "apps/exam", "0.4.0"),
    "mf_handheld": ("med_fabric", "apps/handheld", "0.4.0"),
    "mf_preview": ("med_fabric", "apps/preview", "0.4.0"),
}
roots = {"med_ex": sdk, "med_fabric": fabric}
manifests = [
    json.loads(repo.joinpath("build_support/release_matrix.json").read_text())
    for repo in roots.values()
]
check(manifests[0] == manifests[1], "The committed MedEx and Fabric release matrices differ.")
entries = manifests[0]["packages"]
actual = {
    entry["name"]: (entry["repository"], entry["path"], entry["version"])
    for entry in entries
}
check(len(entries) == len(packages) and actual == packages,
      "Use the MedEx 0.5.0 and Fabric 0.4.0 release commits with the six packages listed in --help.")
for name, (repo, path, expected) in packages.items():
    version_file = roots[repo] / path / "VERSION"
    version = version_file.read_text().strip()
    check(version == expected, f"{name} VERSION must be {expected}, found {version}. Select the correct release commit.")
    print(f"{name} {version}")

tool_versions = sdk.joinpath(".tool-versions").read_text()
check(tool_versions == fabric.joinpath(".tool-versions").read_text(), "Toolchain pins differ between checkouts")
versions = dict(line.split() for line in tool_versions.splitlines())
elixir_version, _, elixir_otp = versions["elixir"].partition("-otp-")
expected_elixir = f"Elixir {elixir_version} (compiled with Erlang/OTP {elixir_otp})"
elixir = call("elixir", "--version")
check(expected_elixir in elixir.splitlines(), f"Use Elixir {versions['elixir']} from .tool-versions. Found {elixir.splitlines()[-1]}.")
print(expected_elixir)
otp = call("erl", "-noshell", "-eval", '{ok,V}=file:read_file(filename:join([code:root_dir(),"releases",erlang:system_info(otp_release),"OTP_VERSION"])),io:put_chars(V),halt().')
check(otp == versions["erlang"], f"Use Erlang/OTP {versions['erlang']} from .tool-versions. Found {otp}.")
print(f"Erlang/OTP {otp}")
node = call("node", "--version")
check(node == "v" + versions["nodejs"], f"Use Node {versions['nodejs']} from .tool-versions. Found {node}.")
print(f"Node {node}; npm {call('npm', '--version')}")
decoder = ctypes.util.find_library("opus")
check(decoder, "Install the system libopus shared decoder for the native protocol oracle (libopus0 on Ubuntu).")
ctypes.CDLL(decoder)
print(f"Opus shared decoder: {decoder}")
PYHOST
run_at 60 "$fabric" bash ops/qc_preflight.sh host isolated "" "$volume"
export PATH="$(pg_config --bindir):$PATH"
printf 'TURN executable: %s\n' "$(command -v turnserver)" >> "$log"
run_at 10 "$fabric" turnserver --version
run_at 60 "$fabric" bash ops/with_enospc_fixture.sh "$run" true

# The browser client is restored into the worktree from the committed lock.
# The browser itself and its system libraries must already be provisioned.
run_at 300 "$fabric/ops" npm ci --ignore-scripts --no-audit --no-fund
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
      run_at 600 "$repo/$project" env MIX_ENV=dev elixir "$repo/build_support/run_project_qc.exs" credo --strict
      if [[ "$repo/$project" != "$fabric/." ]]; then run_at 1800 "$repo/$project" env MIX_ENV=dev elixir "$repo/build_support/run_project_qc.exs" dialyzer; fi
      run_at 600 "$repo/$project" env MIX_ENV=dev elixir "$repo/build_support/run_project_qc.exs" docs
    done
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
# Detached worktrees start without Weld outputs, including when archives were retained.
run_at 1800 "$sdk" build_support/prepare_qualification.sh "$run/sdk-prepared"
if ((start <= 4)); then
  if [[ ! -f "$candidates/upstream.json" ]]; then
    [[ ! -e "$candidates" && ! -L "$candidates" ]] || fail 'New candidate directory must not exist without a verified upstream record'
    mkdir -m 0700 -- "$candidates" "$candidates/archives" "$candidates/before-locks"
    registry_locks=()
    for lock in "$fabric"/apps/*/mix.lock "$fabric"/core/*/mix.lock "$fabric/mix.lock" "$fabric/tools/maintainer/mix.lock" "$sdk/tools/maintainer/mix.lock"; do registry_locks+=(--registry-lock "$lock"); done
    # Reuse the builder's exact synchronization implementation, without its
    # public sync command repeating the complete SDK quality matrix.
    run_at 1800 "$sdk" build_support/check_consumers.sh --registry --prepared-packages "${registry_locks[@]}" --evidence "$candidates/sync-registry" -- "$sdk/build_support/prepare_candidates.sh" _sync "$candidates"
  fi
  if [[ -n $(git -C "$fabric" status --porcelain) ]]; then
    banner "Candidate locks changed. Review $run/med_fabric.patch and rerun with --candidates $candidates."
    fail 'Lock synchronization requires human review; no complete qualification claimed'
  fi
  run_at 30 "$sdk" build_support/prepare_candidates.sh verify-locks "$candidates"
  if [[ ! -f "$candidates/candidate-inputs.json" ]]; then
    # Provisional Fabric Weld is necessary to qualify installed mf_exam bytes.
    # Final release-train Weld/track/publication remains a later human step.
    run_at 2400 "$sdk" build_support/prepare_candidates.sh build "$candidates"
  fi
fi
check_candidate_revisions
if ((start > 4)); then phase_end; fi
# One live signed registry covers installed S9 and every final native/soak gate.
run_at 36000 "$sdk" build_support/check_consumers.sh --registry --registry-manifest "$candidates/candidate-inputs.json" --evidence "$run/installed-registry" -- bash "$self" __registry "$run"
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
