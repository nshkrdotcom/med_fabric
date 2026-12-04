#!/usr/bin/env bash
# One Store/Interop host leaf; qc_services owns its PG18 and HAPI lifetimes.
set -euo pipefail
umask 077
fabric=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
evidence=${1:?Provide the private leaf evidence directory}
[[ $evidence == /* && -d $evidence && -O $evidence && ! -L $evidence ]]
[[ ${MF_SERVICE_STATE:-} == */fabric-qc-services.*/postgres && -d "$MF_SERVICE_STATE/pgdata" ]]
[[ $(psql "$DATABASE_URL" -XAt -v ON_ERROR_STOP=1 -c 'SHOW data_directory') == "$MF_SERVICE_STATE/pgdata" ]]
for suffix in A B; do
  database="core_qualification_$(openssl rand -hex 12)"
  psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "CREATE DATABASE $database"
  url=$(python3 - "$DATABASE_URL" "$database" <<'PY'
from urllib.parse import urlsplit,urlunsplit
import sys
u=urlsplit(sys.argv[1]);assert u.hostname in ('localhost','127.0.0.1')
print(urlunsplit((u.scheme,u.netloc,'/'+sys.argv[2],u.query,u.fragment)))
PY
)
  printf -v "MF_CORE_DATABASE_URL_$suffix" '%s' "$url"
  printf -v "MF_CORE_DEPLOYMENT_UUID_$suffix" '%s' "$(python3 -c 'import uuid;print(uuid.uuid4())')"
  export "MF_CORE_DATABASE_URL_$suffix" "MF_CORE_DEPLOYMENT_UUID_$suffix"
done
export MF_CORE_FHIR_URL="$FHIR_BASE_URL" MF_QUALIFICATION_CORE_REFS="$evidence/core-refs.json"
(
  cd "$fabric/core/interop"
  MIX_ENV=test mix deps.get
  MIX_ENV=test mix deps.get --check-locked
  MIX_ENV=test mix run --no-start -e '
    Code.require_file("../../ops/lab_fhir.exs")
    {:ok, _} = Application.ensure_all_started(:req)
    id = "qualification-core-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    {:ok, refs} = MedFabric.LabFHIR.seed_exam(id, base_url: System.fetch_env!("MF_CORE_FHIR_URL"))
    File.write!(System.fetch_env!("MF_QUALIFICATION_CORE_REFS"), JSON.encode_to_iodata!(refs), [:exclusive])
  '
)
export MF_CORE_PATIENT_REF MF_CORE_ENCOUNTER_REF
MF_CORE_PATIENT_REF=$(jq -er .patient_ref "$evidence/core-refs.json")
MF_CORE_ENCOUNTER_REF=$(jq -er .encounter_ref "$evidence/core-refs.json")
cd "$fabric"
export MF_CORE_QUALIFICATION_EVIDENCE="$evidence/core-consumer"
exec ops/qualify_core_host.sh
