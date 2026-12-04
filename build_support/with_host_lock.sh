#!/usr/bin/env bash
# Builders share this host claim with installed native baselines.
set -euo pipefail
umask 077
lock="/tmp/med-release-host-$(id -u).lock"
if [[ ${MED_QUALIFICATION_HELD_LOCK:-} == "$lock" ]]; then exec "$@"; fi
[[ ! -L $lock && ! -L $lock.claim ]] || { echo 'Unsafe qualification host lock' >&2; exit 2; }
if [[ -e $lock.claim ]]; then
  echo "Previous cleanup is unknown; retained host resource claim: $lock.claim" >&2
  exit 125
fi
# flock retains its descriptor; -o excludes it from the command and descendants.
exec flock -n -o "$lock" env MED_QUALIFICATION_HELD_LOCK="$lock" "$@"
