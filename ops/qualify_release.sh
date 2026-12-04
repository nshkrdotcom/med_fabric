#!/usr/bin/env bash
# Committed-source release qualification. The matrix is the sole scope owner.
set -Eeuo pipefail
umask 077
fabric=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
usage() {
  cat <<'HELP'
Usage: bash ops/qualify_release.sh (--package NAME | --all) --evidence NEW_DIR
  [--preflight] [--turnserver ABSOLUTE] [--volume OWNED_EXT4_DIRECTORY]
  [--enospc-root EXISTING_OWNED_FIXTURE]
  [--artifacts MANIFEST --expectations EXPECTATIONS] [--released PROVENANCE]
  [--sdk SDK_CHECKOUT --sdk-evidence SDK_RELEASE_EVIDENCE]
  [--candidates RETAINED_DIR] [--resume] [--gate ID] [--from STAGE]

Select mf_exam, mf_handheld or mf_preview; --all is the six-package integration.
Archive-backed selected runs need no sibling SDK. Candidate SDK dependencies
must first have source proof from the SDK release runner. Unchanged released
packages use their original archives, real locks and authenticated provenance.
Preflight reports every selected missing input, performs only owned probes,
and never installs packages, downloads inputs or issues qualification receipts.
Provision explicitly using guides/releasing_exam.md and host_inputs.py prepare.
Integrated --resume reuses leaf receipts; --gate runs one leaf and prerequisites.
Diagnostic --from stages: prerequisites dependencies static fast candidates slow.
No publication, deployment or destructive reset is performed.
HELP
}
fail() { printf 'FAIL %s\n' "$*" >&2; exit 2; }
command -v python3 >/dev/null || fail 'Provision Python 3 for host preflight.'
evidence= package= all=false preflight=false turn= volume= sdk= artifacts= expectations= released=
candidates= from= enospc= sdk_evidence= gate= resume=false stages=()
invocation=("$@")
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --all) $all && fail 'Duplicate --all'; all=true; shift ;;
    --preflight) preflight=true; shift ;;
    --resume) resume=true; shift ;;
    --package|--evidence|--turnserver|--volume|--sdk|--artifacts|--expectations|--released|--candidates|--from|--enospc-root|--sdk-evidence|--gate)
      (($# >= 2)) && [[ -n $2 && $2 != --* ]] || fail "Missing value for $1"
      case "$1" in
        --package) [[ -z $package ]] || fail 'Duplicate --package'; package=$2 ;;
        --evidence) [[ -z $evidence ]] || fail 'Duplicate --evidence'; evidence=$2 ;;
        --turnserver) turn=$2 ;;
        --volume) volume=$2 ;;
        --sdk) sdk=$2 ;;
        --sdk-evidence) sdk_evidence=$2 ;;
        --artifacts) artifacts=$2 ;;
        --expectations) expectations=$2 ;;
        --released) released=$2 ;;
        --candidates) candidates=$2 ;;
        --from) from=$2 ;;
        --enospc-root) enospc=$2 ;;
        --gate) gate=$2 ;;
      esac
      shift 2 ;;
    --fix-format) fail 'Release does not mutate formatting; fix and commit first.' ;;
    *) fail "Unknown option: $1" ;;
  esac
done
[[ -n $evidence ]] || fail '--evidence NEW_DIR is required'
selector=(--repo med_fabric --root "$fabric")
if $all; then [[ -z $package ]] || fail 'Choose exactly one selector'; selector+=(--all)
else [[ -n $package ]] || fail 'Choose --package or --all'; selector+=(--package "$package"); fi
# Validate ownership and scope before resolving a sibling, checking a relay,
# allocating worktrees or creating the evidence directory.
python3 "$fabric/build_support/host_inputs.py" plan "${selector[@]}" >/dev/null
# Freeze command-line path meaning in the caller's working directory. Later
# callbacks run from detached worktrees and must never reinterpret a relative
# archive, proof, volume or retained candidate directory there. Keep symlinks
# visible for the input owners' existing trust checks.
for option in evidence artifacts expectations released candidates volume turn enospc sdk_evidence; do
  value=${!option}
  [[ -z $value ]] || printf -v "$option" '%s' "$(realpath -ms -- "$value")"
done
if $all; then
  [[ -z $artifacts ]] || fail 'For --all use --candidates RETAINED_DIR; --artifacts selects an individual Fabric lane'
  [[ -z $sdk_evidence ]] || fail '--sdk-evidence is for independent selected dependency proof'
elif [[ -n $sdk_evidence ]]; then
  [[ -n $sdk && -n $artifacts && -n $expectations ]] || fail '--sdk-evidence needs --sdk, --artifacts and --expectations'
fi
[[ -z $gate || $all == true ]] || fail '--gate requires integrated --all'
$preflight && [[ -z $from ]] || { ! $preflight || fail 'Preflight cannot resume a stage'; }
# An explicitly selected source checkout is also excluded from evidence paths.
if [[ -n $sdk ]]; then
  sdk=$(realpath -e -- "$sdk")
  case "$(realpath -m -- "$evidence")/" in "$sdk/"*) fail 'Evidence cannot be in SDK';; esac
fi
host=("${selector[@]}" --evidence "$evidence")
[[ -z $turn ]] || host+=(--turnserver "$turn")
[[ -z $volume ]] || host+=(--volume "$volume")
[[ -z $enospc ]] || host+=(--enospc-root "$enospc")
unset DATABASE_URL FHIR_BASE_URL PGHOST PGHOSTADDR PGPORT PGDATABASE PGUSER PGPASSWORD \
  PGPASSFILE PGSERVICE PGSERVICEFILE PGOPTIONS MF_SERVICE_STATE MF_EXAM_CONFIG MF_PREVIEW_CONFIG \
  MIX_ENV MIX_TARGET MIX_EXS MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE
if "$resume"; then
  "$all" || fail '--resume currently requires the integrated --all lane'
  [[ -d $evidence && -f $evidence/gates/runner-options.json ]] || fail 'Missing saved integrated runner lane'
  refresh=$(mktemp -d "${evidence}.preflight.XXXXXXXX"); rmdir "$refresh"
  python3 "$fabric/build_support/host_inputs.py" preflight "${selector[@]}" --evidence "$refresh" \
    ${turn:+--turnserver "$turn"} ${volume:+--volume "$volume"} ${enospc:+--enospc-root "$enospc"}
  cp -- "$refresh/host-preflight.json" "$evidence/host-preflight.json"
  cp -- "$refresh/release-plan.json" "$evidence/release-plan.json"
else
  python3 "$fabric/build_support/host_inputs.py" preflight "${host[@]}"
fi
$preflight && exit 0
run=$(realpath -e -- "$evidence")
[[ ! -e /etc/med_fabric/exam.json && ! -L /etc/med_fabric/exam.json ]] || fail 'Use a host without production Exam configuration'
[[ -z ${GIT_CONFIG_COUNT:-} && -z ${GIT_CONFIG_PARAMETERS:-} ]] || fail 'Unset Git configuration overrides'
[[ -z $(git -C "$fabric" status --porcelain) ]] || fail 'Commit reviewed Fabric changes and genuine locks first'
fabric_commit=$(git -C "$fabric" rev-parse HEAD)
launcher="$fabric/ops/qualify_release.sh"
[[ $(git -C "$fabric" hash-object "$launcher") == $(git -C "$fabric" rev-parse "$fabric_commit:ops/qualify_release.sh") ]] || fail 'Commit launcher changes first'
if $all || [[ -n $sdk ]]; then
  sdk=$(realpath -e -- "${sdk:-$fabric/../med_ex}")
  [[ -z $(git -C "$sdk" status --porcelain) ]] || fail 'Commit reviewed SDK source and genuine locks first'
  # Editing owner for all 15 mirrored standalone tooling pairs is med_ex;
  # med_fabric carries exact local copies for standalone operation.
  cmp -- "$fabric/build_support/release_matrix.json" "$sdk/build_support/release_matrix.json"
  cmp -- "$fabric/build_support/host_inputs.py" "$sdk/build_support/host_inputs.py"
  cmp -- "$fabric/build_support/host_inputs_test.py" "$sdk/build_support/host_inputs_test.py"
  cmp -- "$fabric/build_support/archive_registry.exs" "$sdk/build_support/archive_registry.exs"
  cmp -- "$fabric/build_support/check_srtp_source.sh" "$sdk/build_support/check_srtp_source.sh"
  cmp -- "$fabric/build_support/prepare_srtp_input.sh" "$sdk/build_support/prepare_srtp_input.sh"
  cmp -- "$fabric/build_support/receipt_fixture.sh" "$sdk/build_support/receipt_fixture.sh"
  cmp -- "$fabric/build_support/seed_srtp.exs" "$sdk/build_support/seed_srtp.exs"
  cmp -- "$fabric/build_support/stage_srtp_payload.py" "$sdk/build_support/stage_srtp_payload.py"
  cmp -- "$fabric/build_support/stage_srtp_payload_test.py" "$sdk/build_support/stage_srtp_payload_test.py"
  cmp -- "$fabric/build_support/docs_hook.html" "$sdk/build_support/docs_hook.html"
  cmp -- "$fabric/ops/detached_artifacts.exs" "$sdk/build_support/detached_artifacts.exs"
  cmp -- "$fabric/build_support/opus-SHA256SUMS" "$sdk/extensions/med_ex_opus/c_src/vendor/SHA256SUMS"
  cmp -- "$fabric/ops/with_enospc_fixture.sh" "$sdk/qualification/with_enospc_fixture.sh"
  cmp -- "$fabric/apps/exam/test/fixtures/receipt_vectors_v3.json" "$sdk/core/med_core/test/fixtures/receipt_vectors_v3.json"
fi
for value in "$volume" "$candidates"; do
  [[ -z $value ]] && continue
  actual=$(realpath -m -- "$value")
  case "$actual/" in "$fabric/"*) fail 'Evidence/storage cannot be in Fabric';; esac
  if [[ -n $sdk ]]; then case "$actual/" in "$sdk/"*) fail 'Evidence/storage cannot be in SDK';; esac; fi
done
if [[ -n $sdk_evidence ]]; then
  "$sdk/build_support/qualify_ecosystem.sh" verify-proof --evidence "$sdk_evidence" \
    --artifacts "$artifacts" --expectations "$expectations" > "$run/sdk-proof.json"
fi
log="$run/qualification.log"; touch "$log"
printf 'tail -F -- %q\n' "$log"
{
  printf 'Invocation: '; printf '%q ' bash "$launcher" "${invocation[@]}"
  printf '\nFabric %s\n' "$fabric_commit"
  [[ -z $sdk ]] || printf 'MedEx %s\n' "$(git -C "$sdk" rev-parse HEAD)"
} >> "$log"
work="$run/worktrees"; mkdir -p -m 0700 -- "$work"
cleanup() {
  local status=$? name repo
  trap - EXIT
  for name in med_fabric med_ex; do
    if [[ $name == med_fabric ]]; then repo=$fabric; else repo=$sdk; fi
    [[ -n $repo && -e "$work/$name/.git" ]] || continue
    git -C "$work/$name" diff --binary HEAD -- > "$run/$name.patch" || status=1
    if [[ -s "$run/$name.patch" ]]; then printf 'Review uncommitted qualification changes: %s\n' "$run/$name.patch" >&2; status=1; fi
    git -C "$repo" worktree remove --force "$work/$name" >> "$log" 2>&1 || status=1
  done
  ((status == 0)) || rm -f -- "$run/outcome"
  printf '%s\n' "$status" > "$run/exit-status"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
git -C "$fabric" worktree add --quiet --detach "$work/med_fabric" "$fabric_commit" >> "$log" 2>&1
if [[ -n $sdk ]]; then git -C "$sdk" worktree add --quiet --detach "$work/med_ex" "$(git -C "$sdk" rev-parse HEAD)" >> "$log" 2>&1; fi
python3 - "$run" "$work" "$sdk" <<'PY'
import json,sys
from pathlib import Path
run,work=map(Path,sys.argv[1:3]); repos={'med_fabric':str(work/'med_fabric')}
if sys.argv[3]:repos['med_ex']=str(work/'med_ex')
(run/'source-repositories.json').write_text(json.dumps(repos)+'\n')
PY
if [[ -n $expectations ]]; then
  $all || [[ -n $artifacts ]] || fail 'Selected --expectations requires --artifacts'
  cp -- "$(realpath -e -- "$expectations")" "$run/approved-expectations.json"
fi
for option in artifacts released candidates volume turnserver from gate; do
  case "$option" in turnserver) value=$turn;; *) value=${!option};; esac
  [[ -z $value ]] || stages+=("--$option" "$value")
done
export MF_QUALIFICATION_OWNER_TOKEN MF_QUALIFICATION_SDK MF_QUALIFICATION_ENOSPC_ROOT MF_QUALIFICATION_TURNSERVER
MF_QUALIFICATION_ENOSPC_ROOT=$enospc
MF_QUALIFICATION_TURNSERVER=$turn
MF_QUALIFICATION_SDK=
[[ -z $sdk ]] || MF_QUALIFICATION_SDK="$work/med_ex"
MF_QUALIFICATION_OWNER_TOKEN=$(openssl rand -hex 24)
printf '%s\n' "$MF_QUALIFICATION_OWNER_TOKEN" > "$run/owner"
bash "$work/med_fabric/ops/qualify_release_stages.sh" run "$run" "${stages[@]}"
