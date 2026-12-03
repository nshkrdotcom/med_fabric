#!/usr/bin/env bash
# Resolve and compile the actual app projects, not substitutes. Work on a
# disposable source-only copy, leaving original selectors and locks untouched.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd -P)
source "$repo/ops/source_lane_cache.sh"
if [[ ${1:-} == --help ]]; then
  printf '%s\n' 'Usage: MED_EX_SOURCE=JSON [MF_SOURCE_QC_CACHE=/private/root] ops/qc_fabric_sources.sh [--context default|selected] [--app exam|handheld|preview] [--evidence NEW_FILE] [--no-cache]'
  printf '%s\n' '       MF_SOURCE_QC_CACHE=/private/root ops/qc_fabric_sources.sh --prune SHA256'
  exit 0
fi
if [[ ${1:-} == --prune && $# == 2 ]]; then prune_lane "$2"; exit 0; fi
context=selected
apps=(exam handheld preview)
proof=
while (($#)); do
  case "$1" in
    --no-cache) unset MF_SOURCE_QC_CACHE; shift ;;
    --context) [[ $# -ge 2 && $2 =~ ^(default|selected)$ ]] || exit 2; context=$2; shift 2 ;;
    --app) [[ $# -ge 2 && $2 =~ ^(exam|handheld|preview)$ ]] || exit 2; apps=("$2"); shift 2 ;;
    --evidence) [[ $# -ge 2 && $2 == /* && ! -e $2 ]] || exit 2; proof=$2; shift 2 ;;
    *) echo 'Unknown source lane option' >&2; exit 2 ;;
  esac
done
if [[ $context == selected ]]; then
  unset MF_SOURCE_QC_EXPECT_DEFAULT
  : "${MED_EX_SOURCE:?Supply an absolute-path, pinned Git, or versioned Hex family object}"
else
  export MED_EX_SOURCE='{}' MF_SOURCE_QC_EXPECT_DEFAULT=1
fi
export MF_SOURCE_QC_CONTEXT="$context:${apps[*]}"
command -v mix >/dev/null || { echo 'Elixir 1.20 and Mix are required.' >&2; exit 127; }
command -v elixir >/dev/null
umask 077
scratch=$(mktemp -d)
persistent=false
cleanup() {
  local rc=$?
  trap - EXIT
  rm -f -- "$scratch/.mix_sources.json"
  if "$persistent"; then
    if ((rc == 0)); then
      local receipt
      receipt=$(mktemp "$cache/.receipt.XXXXXXXX")
      lane_digest "$scratch" > "$receipt"
      mv -T -- "$receipt" "$scratch/.lane-receipt"
    fi
  elif ((rc == 0)); then
    rm -rf -- "$scratch"
  else
    printf "Source failure evidence retained: %s\n" "$scratch" >&2
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
unset MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE MIX_EXS
export MIX_ENV=test
# Do not copy runtime state or ignored selectors/credentials from the real apps.
# Use only the source directories and named project/build files.
for project in core/domain core/store core/interop apps/exam apps/handheld apps/preview; do
  mkdir -p "$scratch/$project"
  for name in VERSION mix.exs mix.lock .formatter.exs .credo.exs .dialyzer_ignore.exs lib config priv assets build_support test integration README.md; do
    if [[ -e "$repo/$project/$name" ]]; then
      tar -C "$repo/$project" -cf - "$name" | tar -C "$scratch/$project" -xf -
    fi
  done
done
mkdir -p "$scratch/config"
cp "$repo/config/sources.exs" "$scratch/config/"
cp "$repo/VERSION" "$scratch/"
# The root is not a dependency, but retain its baseline lock for the audit.
cp "$repo/mix.lock" "$scratch/"
if [[ -n ${MF_SOURCE_QC_CACHE:-} ]]; then reuse_lane; fi
(cd "$scratch" && sha256sum mix.lock {core,apps}/*/mix.lock) > "$scratch/baseline-locks"
probe() {
  local project=$1
  (cd "$scratch/$project" && elixir -e '
    Mix.start()
    Mix.Project.in_project(:source_qc_probe, ".", [], fn _ ->
      config = Mix.Project.config()
      apps = Enum.map(config[:deps], &elem(&1, 0))
      IO.inspect({config[:app], apps, Keyword.take(config, [:lockfile, :deps_path, :build_path])}, limit: :infinity)
    end)')
}
for app in "${apps[@]}"; do probe "apps/$app" > "$scratch/$app-before"; done
for app in "${apps[@]}"; do
  if grep -q '/source_contexts/' "$scratch/$app-before"; then echo "Unexpected default context: $app" >&2; exit 1; fi
done
if [[ $context == selected ]]; then printf '%s\n' "$MED_EX_SOURCE" > "$scratch/.mix_sources.json"; fi
for app in "${apps[@]}"; do
  (
    cd "$scratch/apps/$app"
    export MF_SOURCE_QC_PROFILE=$app
    if [[ $context != default ]]; then mix deps.get; fi
    mix deps.get --check-locked
    mix deps.tree
    if [[ $app == preview ]]; then
      # Every source selector owns another Bundlex build/cache. Verify and seed
      # that actual cache before compilation; a worktree's cache is unrelated.
      native_inputs=$(mktemp -d "$scratch/preview-srtp.XXXXXXXX")
      bash "$repo/build_support/prepare_srtp_input.sh" "$PWD" "$native_inputs/input.json"
    fi
    mix compile --warnings-as-errors
    mix run --no-start "$repo/ops/prove_fabric_sources.exs"
    mix test --exclude integration --exclude enospc --exclude startup_deadline
  )
done

if [[ $context == selected ]]; then rm "$scratch/.mix_sources.json"; fi
for app in "${apps[@]}"; do probe "apps/$app" > "$scratch/$app-after"; cmp "$scratch/$app-before" "$scratch/$app-after"; done
(cd "$scratch" && sha256sum --check baseline-locks)
if [[ -n $proof ]]; then
  python3 - "$proof" "$scratch" "$context" "${apps[@]}" <<'PYSOURCE'
import hashlib,json,shutil,sys
from pathlib import Path
proof,root,context,*apps=sys.argv[1:];root=Path(root)
retained=Path(proof+'.locks');retained.mkdir(mode=0o700);locks={};files={}
for p in sorted(root.rglob('mix.lock')):
 relative=p.relative_to(root)
 if 'deps' in relative.parts:continue
 if p.is_symlink() or not p.is_file():raise RuntimeError('Invalid source lock')
 target=retained/('__'.join(relative.parts));shutil.copyfile(p,target)
 locks[str(relative)]=hashlib.sha256(target.read_bytes()).hexdigest()
 files[str(relative)]=str(target)
Path(proof).write_text(json.dumps({'schema':'medfabric.source_lane.v1','status':'passed',
 'context':context,'applications':apps,'locks':locks,'lock_files':files},sort_keys=True)+'\n')
PYSOURCE
fi
echo 'Actual Fabric source context, module ownership and preserved default locks passed.'
