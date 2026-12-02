#!/usr/bin/env bash
# Qualification input only; ordinary package configuration stays unchanged.
set -euo pipefail
umask 077
tool=$(cd "$(dirname "$0")" && pwd -P)
[[ $# == 2 ]] || { echo 'Use prepare_srtp_input.sh PROJECT NEW_INPUT_REPORT' >&2; exit 2; }
proof=${MED_EX_SRTP_PREBUILT_EXPECTATIONS:-}
[[ $proof == /* && -f $proof && ! -L $proof ]] || {
  echo 'Supply MED_EX_SRTP_PREBUILT_EXPECTATIONS with an independently frozen target payload; see releasing guide.' >&2
  exit 2
}
project=$(realpath -e -- "$1")
output=$(realpath -m -- "$2")
[[ ! -e $output && ! -L $output ]]
cd "$project"
# These providers are pure Elixir. Seed and verify the real scoped cache before
# compiling ex_libsrtp, which otherwise downloads an unchecked prebuilt payload.
mix deps.compile --include-children bundlex membrane_precompiled_dependency_provider
mix run --no-compile --no-deps-check --no-start "$tool/seed_srtp.exs" seed "$proof" "$output"
