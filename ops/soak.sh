#!/usr/bin/env bash
# Two long installed-artifact soaks; use the selected release runner for builds.
set -Eeuo pipefail
umask 077
fabric=$(cd "$(dirname "$0")/.." && pwd -P)
manifest= expected= volume= evidence= turn=
while (($#)); do
  case "$1" in
    --help|-h)
      echo 'Usage: ops/soak.sh --artifacts MANIFEST --expectations EXPECTATIONS --volume OWNED_EXT4_DIR --evidence NEW_DIR [--turnserver ABSOLUTE]'
      exit 0 ;;
    --artifacts|--expectations|--volume|--evidence|--turnserver)
      (($# >= 2)) || exit 2
      case "$1" in
        --artifacts) manifest=$(realpath -e -- "$2");;
        --expectations) expected=$(realpath -e -- "$2");;
        --volume) volume=$(realpath -e -- "$2");;
        --evidence) evidence=$(realpath -m -- "$2");;
        --turnserver) turn=$2;;
      esac
      shift 2 ;;
    *) echo 'Unknown soak option' >&2; exit 2;;
  esac
done
[[ -n $manifest && -n $expected && -n $volume && -n $evidence ]] || { echo 'Supply exact artifacts, independent expectations, ext4 volume and new evidence.' >&2; exit 2; }
sdk=$(cd "$fabric/../med_ex" && pwd -P)
case "$evidence/" in "$fabric/"*|"$sdk/"*) echo 'Evidence must be external' >&2; exit 2;; esac
[[ -d $volume && ! -L $volume && -O $volume && -w $volume && $(findmnt -T "$volume" -no FSTYPE) == ext4 ]]
[[ ! -e $evidence && ! -L $evidence ]]
mkdir -m 0700 -- "$evidence"
export MF_RELEASE_EXPECTATIONS="$expected" MF_QUALIFICATION_TURNSERVER="$turn"
export MED_EX_OPUS_TARBALL="${MED_EX_OPUS_TARBALL:-${XDG_CACHE_HOME:-$HOME/.cache}/med_ex_opus/opus-1.5.2.tar.gz}"
if [[ -n $turn ]]; then [[ $turn == /* && -x $turn ]] || exit 2; export PATH="$(dirname "$turn"):$PATH"; fi
# No loop/mount privilege is needed for a soak on an already authorized volume.
setsid "$sdk/build_support/check_consumers.sh" --registry --registry-manifest "$manifest" \
  --registry-expectations "$expected" --registry-lock "$fabric/mix.lock" \
  --evidence "$evidence/registry" -- bash -euo pipefail -c '
    fabric=$1; manifest=$2; evidence=$3; volume=$4
    cd "$fabric"
    for mode in off isolated; do
      ops/qc_native.sh --suite soak --seconds 1740 --preview "$mode" \
        --artifacts "$manifest" --expectations "$MF_RELEASE_EXPECTATIONS" \
        --volume "$volume" --evidence "$evidence/soak-$mode"
    done
  ' soak "$fabric" "$manifest" "$evidence" "$volume" &
owner=$!
stop() {
  local status=$1
  trap '' INT TERM
  kill -TERM -- "-$owner" 2>/dev/null || true
  wait "$owner" || true
  exit "$status"
}
trap 'stop 130' INT
trap 'stop 143' TERM
status=0
wait "$owner" || status=$?
printf '%s\n' "$status" > "$evidence/exit-status"
exit "$status"
