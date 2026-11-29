#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

usage() {
  cat <<'HELP'
Usage: bash ops/qualify_medex_0_5_fabric_0_4.sh [--preflight | [--from STAGE] [--fix-format]]
       [--turnserver /path/to/turnserver] [--evidence NEW_DIR]
       [--candidates NEW_OR_RETAINED_DIR] [--volume OWNED_EXT4_DIRECTORY]

Run both committed sibling checkouts in private detached worktrees.
With --preflight, verify the host and exercise test-mount setup and cleanup only.
The default run executes all gates. --from and --fix-format are diagnostic.
Stages: prerequisites dependencies static fast candidates slow.

Release packages: med_ex 0.5.0, med_ex_opus 0.4.0, med_ex_rtc 0.3.0,
mf_exam 0.4.0, mf_handheld 0.4.0, and mf_preview 0.4.0.

Host requirements:
  Linux with /proc, Bash/GNU tools, and an unprivileged login. Ubuntu 26.04.1 LTS
  x86-64 under WSL2 passed host preflight. Full qualification was not established.
  Install Elixir 1.20.5 built for OTP 29, Erlang 29.1.2, and Node 24.19.0
  using both checkouts' .tool-versions. Provide Git, Python 3, C build tools,
  OpenSSL, jq, curl, a libopus shared decoder, and PostgreSQL 18 server binaries.
  A reachable local Docker daemon with the HAPI image pinned in
  ops/qc_preflight.sh. Hex and npm must be reachable or caches must be populated.
  Playwright Chromium for ops/package-lock.json. From Fabric, provision with:
    npm ci --prefix ops
    npm exec --prefix ops -- playwright install chromium
  The runner restores npm dependencies only in its scratch worktree.
  Coturn's turnserver on PATH or --turnserver /absolute/path/to/turnserver.
  A checksum-matching Opus 1.5.2 archive in the med_ex_opus cache, or set
  MED_EX_OPUS_TARBALL to its absolute path. See ops/qc_preflight.sh for the hash.
  Writable ext4 soak storage and Linux loop devices. The disk-full helper uses
  noninteractive sudo for losetup, mount, chown and umount on its own image.
  Keep existing Exam deployments off the qualification host.

Logs, source identities and any lock or formatting patches stay outside the
checkouts. The runner does not install system packages, commit, or publish.
HELP
}

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

invocation=("$@")
evidence= turn= preflight=false diagnostic=false
stages=()
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --preflight) preflight=true; stages+=("$1"); shift ;;
    --fix-format) diagnostic=true; stages+=("$1"); shift ;;
    --evidence|--turnserver|--from|--candidates|--volume)
      (($# >= 2)) && [[ -n $2 && $2 != --* ]] || fail "Missing value for $1"
      case "$1" in
        --evidence) evidence=$2 ;;
        --turnserver) turn=$2 ;;
        --from)
          case "$2" in prerequisites|dependencies|static|fast|candidates|slow) ;; *) fail "Unknown stage: $2" ;; esac
          diagnostic=true
          stages+=("$1" "$2")
          ;;
        --candidates|--volume) stages+=("$1" "$(realpath -m -- "$2")") ;;
      esac
      shift 2
      ;;
    *) fail "Unknown option: $1" ;;
  esac
done
if $preflight && $diagnostic; then fail '--preflight cannot be combined with --from or --fix-format'; fi

[[ $(uname -s) == Linux && -r /proc/self/status ]] || fail 'Use a Linux qualification host with /proc mounted.'
((EUID != 0)) || fail 'Run as an ordinary user. PostgreSQL initdb requires it, and the fixture uses sudo only for mount operations.'
for tool in git realpath mktemp sha256sum openssl; do
  command -v "$tool" >/dev/null || fail "Missing prerequisite: $tool"
done
fabric=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
sdk=$(cd "$fabric/../med_ex" && pwd -P) || fail 'Expected a sibling med_ex checkout'
[[ -z ${GIT_CONFIG_COUNT:-} && -z ${GIT_CONFIG_PARAMETERS:-} ]] || fail 'Unset Git configuration overrides for qualification'
for repo in "$fabric" "$sdk"; do
  [[ $(git -C "$repo" rev-parse --show-toplevel) == "$repo" ]] || fail "Expected a checkout: $repo"
done
fabric_commit=$(git -C "$fabric" rev-parse --verify HEAD)
sdk_commit=$(git -C "$sdk" rev-parse --verify HEAD)
git -C "$fabric" cat-file -e "$fabric_commit:ops/qualify_release_stages.sh" ||
  fail 'Commit the qualification tooling before running it'
launcher="$fabric/ops/qualify_medex_0_5_fabric_0_4.sh"
committed_launcher=$(git -C "$fabric" rev-parse "$fabric_commit:ops/${launcher##*/}")
[[ $(git -C "$fabric" hash-object -- "$launcher") == "$committed_launcher" ]] ||
  fail 'Commit launcher changes before running qualification'

if [[ -n $turn ]]; then
  [[ $turn == /* && ${turn##*/} == turnserver && -f $turn && -x $turn ]] ||
    fail '--turnserver requires an absolute path to an executable named turnserver'
  export PATH="$(dirname -- "$turn"):$PATH"
fi
command -v turnserver >/dev/null || fail 'Coturn is required for the RTC and Preview tests. Add turnserver to PATH or pass --turnserver /absolute/path/to/turnserver.'
export MED_EX_OPUS_TARBALL="${MED_EX_OPUS_TARBALL:-${XDG_CACHE_HOME:-$HOME/.cache}/med_ex_opus/opus-1.5.2.tar.gz}"

outside_checkouts() {
  case "$1/" in
    "$fabric/"*|"$sdk/"*) fail 'Evidence and test storage must be outside the source checkouts' ;;
  esac
}
if [[ -n $evidence ]]; then
  run=$(realpath -m -- "$evidence")
  outside_checkouts "$run"
  mkdir -m 0700 -- "$run" || fail 'Evidence directory must be new'
else
  parent=$(realpath -e -- "${TMPDIR:-/var/tmp}")
  outside_checkouts "$parent"
  run=$(mktemp -d "$parent/med-release-qualification.XXXXXXXX")
fi

log="$run/qualification.log"
: > "$log"
printf 'tail -F -- %q\n' "$log"
printf 'Invocation: ' >> "$log"
printf '%q ' bash "$launcher" "${invocation[@]}" >> "$log"
{
  printf '\nMedEx %s\nFabric %s\n' "$sdk_commit" "$fabric_commit"
  printf 'Host: %s\n' "$(uname -srm)"
  if [[ -r /etc/os-release ]]; then
    sed -n '/^PRETTY_NAME=/p' /etc/os-release
  fi
} >> "$log"

work="$run/worktrees"
mkdir -m 0700 -- "$work"
cleanup() {
  local status=$? repo name
  trap - EXIT
  for name in med_fabric med_ex; do
    if [[ $name == med_fabric ]]; then repo=$fabric; else repo=$sdk; fi
    if [[ -e "$work/$name/.git" ]]; then
      if ! git -C "$work/$name" diff --binary HEAD -- > "$run/$name.patch"; then
        printf 'Could not save the worktree diff. Inspect %s\n' "$work/$name" >&2
        status=1
        continue
      fi
      if [[ -s "$run/$name.patch" ]]; then
        printf 'Review the worktree diff: %s\n' "$run/$name.patch" >&2
        if ((status == 0)); then status=1; fi
      fi
      if ! git -C "$repo" worktree remove --force "$work/$name" >> "$log" 2>&1; then
        printf 'Worktree cleanup failed. Inspect %s\n' "$work/$name" >&2
        status=1
      fi
    fi
  done
  if ((status)); then rm -f -- "$run/outcome"; fi
  printf '%s\n' "$status" > "$run/exit-status"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for ((i=0; i<${#stages[@]}; i++)); do
  case "${stages[i]}" in
    --candidates|--volume) outside_checkouts "${stages[i+1]}"; ((i+=1)) ;;
  esac
done
git -C "$sdk" worktree add --quiet --detach "$work/med_ex" "$sdk_commit" >> "$log" 2>&1 ||
  fail "Could not create MedEx worktree. See $log"
git -C "$fabric" worktree add --quiet --detach "$work/med_fabric" "$fabric_commit" >> "$log" 2>&1 ||
  fail "Could not create Fabric worktree. See $log"

# Let the stages and their callbacks authenticate against this run.
export MF_QUALIFICATION_OWNER_TOKEN
MF_QUALIFICATION_OWNER_TOKEN=$(openssl rand -hex 24)
printf '%s\n' "$MF_QUALIFICATION_OWNER_TOKEN" > "$run/owner"
bash "$work/med_fabric/ops/qualify_release_stages.sh" run "$run" "${stages[@]}"
