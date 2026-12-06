#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
umask 077

for tool in mix node openssl curl psql jq ps timeout; do
  command -v "$tool" >/dev/null || { echo "Missing prerequisite: $tool. See guides/releasing_exam.md for explicit host setup." >&2; exit 1; }
done
[[ -d ops/node_modules/playwright ]] || { echo "Run npm ci --prefix ops and explicitly install the locked Chromium revision." >&2; exit 1; }

mode=
relay_args=()
installed_consumers=
evidence=
while (( $# )); do
  case "$1" in
    --release) mode=--release; shift ;;
    --local-relay) relay_args=(--local-relay); shift ;;
    --evidence)
      [[ $# -ge 2 && $2 == /* && ! -e $2 ]] || exit 2
      evidence=$2; shift 2 ;;
    --installed-consumers)
      [[ $# -ge 2 ]] || exit 2
      installed_consumers=$(realpath -e -- "$2")
      shift 2 ;;
    *) echo "Usage: $0 [--release --installed-consumers DIR]" >&2; exit 2 ;;
  esac
done
if [[ "$mode" == --release && -z "$installed_consumers" ]]; then
  echo 'Release verification requires the exact installed archive consumers; no source release fallback.' >&2
  exit 2
fi
fabric=$(pwd -P)
exam_project=${installed_consumers:+$installed_consumers/exam}
exam_project=${exam_project:-$fabric/apps/exam}

if [[ -n $evidence ]]; then
  mkdir -m 0700 "$evidence"
  work=$evidence
else
  work="$(mktemp -d "${TMPDIR:-/tmp}/med-fabric-browser.XXXXXXXX")"
fi
export MF_EXAM_ID="exam-$(openssl rand -hex 8)"
unset MF_EXAM_CONFIG
deployment_uuid="$(node -e 'console.log(require("node:crypto").randomUUID())')"
export MF_HTTP_PORT="${MF_HTTP_PORT:-14000}"
# Match the exact Origin enforced by the browser acquisition socket.
export MF_PUBLIC_ORIGIN="http://127.0.0.1:$MF_HTTP_PORT"
export MF_PATIENT_ACCESS_KEY="$(openssl rand -hex 24)"
export MF_CLINICIAN_ACCESS_KEY="$(openssl rand -hex 24)"
export MF_PATIENT_ACTOR="patient"
export MF_CLINICIAN_ACTOR="clinician"
cookie_secret="$(openssl rand -hex 48)"
export MF_BROWSER_EVIDENCE="$work/browser-evidence.json"
export MF_SERVICE_STATE="$work/services"

owns_hapi=false
[[ -n "${FHIR_BASE_URL:-}" ]] || owns_hapi=true
pid=""
exam_alive() {
  local parent
  [[ -n "$pid" ]] || return 1
  parent="$(ps -p "$pid" -o ppid= 2>/dev/null)" || return 1
  [[ "${parent//[[:space:]]/}" == "$$" ]] && kill -0 "$pid" 2>/dev/null
}
stop_exam() {
  local attempt
  [[ -n "$pid" ]] || return 0

  if exam_alive; then
    kill -TERM "$pid" 2>/dev/null || true
    for ((attempt=0; attempt<20; attempt++)); do
      exam_alive || break
      sleep 0.25
    done
  fi
  if exam_alive; then
    kill -KILL "$pid" 2>/dev/null || true
    for ((attempt=0; attempt<8; attempt++)); do
      exam_alive || break
      sleep 0.25
    done
  fi
  if kill -0 "$pid" 2>/dev/null; then
    echo "Exam exit could not be confirmed. Evidence directory $work" >&2
    return 1
  fi
  wait "$pid" 2>/dev/null || true
  pid=""
}
cleanup() {
  local status=$? stopped=true
  trap - EXIT
  stop_exam || stopped=false
  if [[ "$MF_SERVICE_STATE" == "$work/services" && -d "$MF_SERVICE_STATE" ]]; then
    ops/local_services.sh stop || stopped=false
  fi
  if ! "$stopped"; then
    printf 'Service cleanup failed. Evidence directory %s\n' "$work" >&2
    exit 1
  elif [[ -n $evidence || $status != 0 || "${MF_BROWSER_KEEP:-0}" == 1 ]]; then
    printf 'Evidence directory %s\n' "$work"
  else
    rm -rf -- "$work"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -z "${DATABASE_URL:-}" || -z "${FHIR_BASE_URL:-}" ]]; then
  native_env="$(ops/local_services.sh start)"
  eval "$native_env"
fi

psql -Xq "$DATABASE_URL" -c 'SELECT 1' >/dev/null
curl -fsS --max-time 5 -H 'Accept: application/fhir+json' "${FHIR_BASE_URL%/}/metadata" |
  jq -e '.fhirVersion == "4.0.1"' >/dev/null


export MF_ENCOUNTERS_FILE="$work/refs.json"
if [[ -n "$installed_consumers" ]]; then
  elixir ops/detached_artifacts.exs installed "$installed_consumers/artifacts.json" \
    "$exam_project" exam "$work/exam-installed.json"
  (cd "$exam_project" && MIX_ENV=prod mix run --no-start "$fabric/ops/seed_exam.exs")
else
  for mix_env in dev test; do
    (cd "$exam_project" && MIX_ENV="$mix_env" mix deps.get)
  done
  (cd "$exam_project" && mix run --no-start "$fabric/ops/seed_exam.exs")
fi

# Native transition checks share the browser verifier's isolated services.
# Core projects have their own dependency/build roots outside the exam overlay.
if [[ "$mode" != --release ]]; then
  for package in core/store core/interop; do
    (cd "$package" && env -u MIX_EXS -u MIX_DEPS_PATH -u MIX_BUILD_PATH -u MIX_BUILD_ROOT -u MIX_LOCKFILE \
      -u MIX_ENV mix test integration)
  done
  (cd apps/exam && mix test integration)
fi

if [[ "$mode" == "--release" ]]; then
  (cd "$exam_project" && export MIX_ENV=prod &&
    mix release mf_exam --path "$work/release") >"$work/release.log" 2>&1 ||
    { cat "$work/release.log" >&2; exit 1; }
fi

# Only the Exam child receives this file selector. Tooling and integration
# tests continue to use their own disposable service inputs.
printf '%s\n' "$DATABASE_URL" > "$work/database.credential"
printf '%s\n' "$cookie_secret" > "$work/cookie.credential"
jq -n --arg root "$work" --arg uuid "$deployment_uuid" \
  --arg origin "$MF_PUBLIC_ORIGIN" --arg port "$MF_HTTP_PORT" \
  '{deployment_uuid: $uuid, encounters_file: ($root + "/refs.json"),
    artifact_dir: ($root + "/acquisitions"), public_origin: $origin, http_port: $port,
    database_url_file: ($root + "/database.credential"),
    secret_key_base_file: ($root + "/cookie.credential")}' > "$work/exam.json"

if ((${#relay_args[@]})); then
  [[ -n ${MF_QUALIFICATION_TURN_SECRET:-} && -n ${MED_EX_RTC_TURN_URL:-} ]] || { echo 'Use the owned REST relay fixture' >&2; exit 2; }
  printf '%s\n' "$MF_QUALIFICATION_TURN_SECRET" > "$work/turn.credential"
  jq --arg urls "$MED_EX_RTC_TURN_URL" --arg secret "$work/turn.credential" \
    '. + {turn_urls:$urls,turn_secret_file:$secret,relay_only:true}' "$work/exam.json" > "$work/exam.pending.json"
  mv -- "$work/exam.pending.json" "$work/exam.json"
fi

start_exam() {
  local attempt probe=0
  [[ "$MF_HTTP_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$MF_HTTP_PORT >= 1024 && 10#$MF_HTTP_PORT <= 65535 )) ||
    { echo "Invalid MF_HTTP_PORT: $MF_HTTP_PORT" >&2; return 1; }
  timeout 2 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$MF_HTTP_PORT" 2>/dev/null || probe=$?
  if [[ "$probe" != 1 ]]; then
    echo "Exam port $MF_HTTP_PORT is occupied or could not be checked." >&2
    return 1
  fi

  if [[ "$mode" == "--release" ]]; then
    (cd "$work" && exec env MF_EXAM_CONFIG="$work/exam.json" "$work/release/bin/mf_exam" start) >>"$work/exam.log" 2>&1 &
  else
    (cd "$exam_project" && exec env MF_EXAM_CONFIG="$work/exam.json" mix run --no-halt) >>"$work/exam.log" 2>&1 &
  fi
  pid=$!
  for ((attempt=0; attempt<120; attempt++)); do
    exam_alive || break
    if [[ "$(curl -sS --noproxy '*' --max-time 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$MF_HTTP_PORT/encounters/$MF_EXAM_ID" 2>/dev/null || true)" == 403 ]] &&
      exam_alive; then
      return
    fi
    sleep 1
  done
  cat "$work/exam.log" >&2
  return 1
}

start_exam
node ops/browser/check.mjs --capture "${relay_args[@]}"
stop_exam
start_exam
node ops/browser/check.mjs "${relay_args[@]}"
stop_exam
if "$owns_hapi"; then ops/local_services.sh restart-hapi; fi
start_exam
node ops/browser/check.mjs --after-restart "${relay_args[@]}"

# A disposable real browser loses a create reply and then its active renderer.
node ops/browser/check.mjs --reload-faults "${relay_args[@]}"
