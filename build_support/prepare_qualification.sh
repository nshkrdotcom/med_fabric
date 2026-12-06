#!/usr/bin/env bash
# Prepare the sole Fabric Weld artifact using this repository's own maintainer.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd -P)
evidence=$(realpath -m -- "${1:?Supply a new private preparation evidence directory}")
cd "$root"
[[ ! -e .mix_sources.json && ! -L .mix_sources.json ]] || {
  echo 'Prepare uses the default genuine registry lock context.' >&2; exit 2;
}
test -z "$(git status --porcelain)"
source "$root/build_support/receipt_fixture.sh"
medex_receipt_fixture "$root/apps/exam/test/fixtures/receipt_vectors_v3.json"
test -f core/store/priv/sql/001_schema_v3.sql
test -f apps/exam/priv/static/acquisition.js
test -f apps/exam/priv/static/exam.js
mkdir -m 0700 -- "$evidence"
exec > >(tee "$evidence/prepare.log") 2>&1
trap 'printf "%s\n" "$?" > "$evidence/exit-status"' EXIT
unset MIX_ENV MIX_EXS MIX_TARGET MIX_DEPS_PATH MIX_LOCKFILE MIX_BUILD_PATH MIX_BUILD_ROOT
cd "$root/tools/maintainer"
mix deps.get --check-locked
mix weld help project
mix weld help prepare
manifest="$root/build_support/weld.exs"
mix weld setup --manifest "$manifest"
mix weld plan --manifest "$manifest" --artifact mf_exam --format json > "$evidence/plan.json"
mix weld project --manifest "$manifest" --artifact mf_exam --kind live
# Weld resolves dependencies in a fresh Hex home. Forward the signed loopback
# repository selected by the candidate builder into that isolated resolver.
registry_args=()
registry=$(mix hex.repo show hexpm --url)
if [[ $registry == http://127.0.0.1:* ]]; then
  key="$evidence/registry-public.pem"
  elixir -e '
    [config, url, path] = System.argv()
    {:ok, terms} = :file.consult(String.to_charlist(config))
    %{url: ^url, public_key: pem} = terms[:"$repos"]["hexpm"]
    File.write!(path, pem, [:exclusive])
  ' "${HEX_HOME:?Candidate registry requires its configured Hex home}/hex.config" "$registry" "$key"
  registry_args=(--registry-url "$registry" --registry-public-key "$key")
fi
mix weld prepare "${registry_args[@]}" --manifest "$manifest" --artifact mf_exam "${@:2}"
mix weld path --manifest "$manifest" --artifact mf_exam --kind bundle > "$evidence/bundle-path"
test -z "$(git -C "$root" status --porcelain)"
