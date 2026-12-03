#!/usr/bin/env bash
# Reuse the selected installed consumer in a fresh scoped pkg-config build.
set -euo pipefail
umask 077
tool=$(cd "$(dirname "$0")" && pwd -P)
[[ $# == 3 ]] || { echo 'Use check_srtp_source.sh PROJECT NEW_COPY NEW_INPUT_REPORT' >&2; exit 2; }
source_project=$(realpath -e -- "$1")
copy=$(realpath -m -- "$2")
report=$(realpath -m -- "$3")
[[ ! -e $copy && ! -L $copy && ! -e $report && ! -L $report ]]
case "$copy/" in "$source_project/"*) echo 'Use an external fresh consumer copy' >&2; exit 2;; esac
python3 - "$source_project" "$copy" <<'PY'
from pathlib import Path
import shutil,sys
source,target=map(Path,sys.argv[1:])
shutil.copytree(source,target,ignore=shutil.ignore_patterns('deps','_build','.git','.weld'),symlinks=False)
config=target/'config/config.exs';config.parent.mkdir(exist_ok=True)
with config.open('a') as out:
 out.write('\nimport Config\nconfig :bundlex, :disable_precompiled_os_deps, apps: [:ex_libsrtp]\n')
PY
cd "$copy"
export MIX_ENV=test
unset MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE MIX_EXS MIX_TARGET
mix deps.get --check-locked
mix compile --warnings-as-errors
mix run --no-compile --no-deps-check --no-start "$tool/seed_srtp.exs" source-check "$report"
