#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
: "${MF_CORE_DATABASE_URL_A:?Dedicated database A required}"
: "${MF_CORE_DATABASE_URL_B:?Dedicated database B required}"
: "${MF_CORE_DEPLOYMENT_UUID_A:?Stable independent deployment UUID A required}"
: "${MF_CORE_DEPLOYMENT_UUID_B:?Stable independent deployment UUID B required}"
: "${MF_CORE_FHIR_URL:?Explicit test FHIR destination required}"
: "${MF_CORE_PATIENT_REF:?Existing synthetic Patient reference required}"
: "${MF_CORE_ENCOUNTER_REF:?Existing synthetic Encounter reference required}"
[[ $MF_CORE_DATABASE_URL_A != "$MF_CORE_DATABASE_URL_B" ]]
[[ $MF_CORE_DEPLOYMENT_UUID_A != "$MF_CORE_DEPLOYMENT_UUID_B" ]]
if [[ -n ${MF_CORE_QUALIFICATION_EVIDENCE:-} ]]; then
  [[ $MF_CORE_QUALIFICATION_EVIDENCE == /* && ! -e $MF_CORE_QUALIFICATION_EVIDENCE ]]
  mkdir -m 0700 "$MF_CORE_QUALIFICATION_EVIDENCE"
  work=$MF_CORE_QUALIFICATION_EVIDENCE
else
  work=$(mktemp -d "${TMPDIR:-/tmp}/mf-core-consumer.XXXXXXXX")
fi
trap 'status=$?; printf "Core host evidence: %s (exit %s)\n" "$work" "$status"; exit "$status"' EXIT
mkdir -p "$work/core" "$work/examples"
for component in domain store interop; do
  mkdir -p "$work/core/$component"
  tar -C "core/$component" --exclude=./_build --exclude=./deps --exclude=./.elixir_ls \
    --exclude='*.tar' -cf - . | tar -C "$work/core/$component" -xf -
done
cp -a examples/clinical_core "$work/examples/"
if [[ -f .mix_sources.json ]]; then
  mkdir -p "$work/config"
  cp config/sources.exs "$work/config/sources.exs"
  cp .mix_sources.json "$work/.mix_sources.json"
fi
cd "$work/examples/clinical_core"
# The private copied context retains explicit SDK selection when supplied.
# Default use keeps the bounded published requirement. No Exam participates.
mix deps.get
mix deps.get --check-locked
mix deps.tree > "$work/dependency-tree.txt"
mix compile --warnings-as-errors
mix test --warnings-as-errors | tee "$work/test.log"

mix run --no-start -e '
  lock = Path.expand(Mix.Project.config()[:lockfile] || "mix.lock")
  File.cp!(lock, "active-mix.lock")
'
