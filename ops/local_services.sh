#!/usr/bin/env bash
set -euo pipefail
umask 077

state="${MF_SERVICE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/med-fabric}"
cache="${MF_SERVICE_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/med-fabric}"
pg_port="${MF_POSTGRES_PORT:-15432}"
hapi_port="${MF_HAPI_PORT:-18080}"
maven_version=3.9.11
hapi_revision=103fd012c060d9fe0fd2cc3adc0048857ea9976e
hapi_source="$cache/hapi-fhir-jpaserver-starter-$hapi_revision"
hapi_archive="$hapi_source/target/ROOT.war"
native_db_url="postgresql://med_fabric@127.0.0.1:$pg_port/med_fabric_dev"
native_fhir_url="http://127.0.0.1:$hapi_port/fhir"

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

validate_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1024 && 10#$port <= 65535 )) ||
    die "Configure a port between 1024 and 65535: $port"
}

pg_bin() {
  if [[ -n ${MED_FABRIC_PG_BINDIR:-} ]]; then
    [[ "$MED_FABRIC_PG_BINDIR" == /* ]] || die "MED_FABRIC_PG_BINDIR must be absolute"
    printf '%s\n' "$MED_FABRIC_PG_BINDIR"
  elif command -v pg_ctl >/dev/null; then
    dirname "$(command -v pg_ctl)"
  elif command -v pg_config >/dev/null; then
    pg_config --bindir
  else
    die "Install PostgreSQL server binaries and add their bin directory to PATH."
  fi
}

start_postgres() {
  local bin
  bin="$(pg_bin)"
  for name in initdb pg_ctl createdb psql; do
    [[ -x "$bin/$name" ]] || die "Missing PostgreSQL server executable: $bin/$name"
  done
  "$bin/initdb" --version | grep -Eq '^initdb \(PostgreSQL\) 18\.' ||
    die "Activate PostgreSQL 18 binaries."
  if [[ -s "$state/pgdata/PG_VERSION" && ! -s "$state/pg.pass" ]]; then
    die "Choose a fresh MF_SERVICE_STATE or supply DATABASE_URL for the existing cluster."
  fi
  if [[ ! -s "$state/pgdata/PG_VERSION" ]]; then
    openssl rand -hex 24 >"$state/pg.pass"
    "$bin/initdb" -D "$state/pgdata" --username=med_fabric --encoding=UTF8 --locale=C --auth=scram-sha-256 --pwfile="$state/pg.pass" >>"$state/postgres.log" 2>&1 ||
      die "PostgreSQL initialization failed. See $state/postgres.log"
  fi

  local password
  password="$(cat "$state/pg.pass")"
  native_db_url="postgresql://med_fabric:$password@127.0.0.1:$pg_port/med_fabric_dev"
  if ! "$bin/pg_ctl" -D "$state/pgdata" status >/dev/null; then
    "$bin/pg_ctl" -D "$state/pgdata" -l "$state/postgres.log" \
      -o "-h 127.0.0.1 -p $pg_port -k ''" -w start >&2 ||
      die "PostgreSQL startup failed. See $state/postgres.log"
  fi

  if ! "$bin/psql" -Xq "$native_db_url" -c 'SELECT 1' >/dev/null 2>&1; then
    PGPASSWORD="$password" "$bin/createdb" --host=127.0.0.1 --port="$pg_port" --username=med_fabric med_fabric_dev
  fi
}

verified_tar() {
  local url="$1" digest="$2" archive="$3" actual
  if [[ ! -f "$archive" ]]; then
    curl -fsSL --retry 2 --connect-timeout 15 --max-time 300 "$url" -o "$archive.partial"
    mv "$archive.partial" "$archive"
  fi
  actual="$(shasum -a 256 "$archive")"
  [[ "${actual%% *}" == "$digest" ]] ||
    die "Checksum mismatch for $archive. Remove the cached archive and retry."
}

hapi_build_receipt() {
  local action=$1 java=${JAVA_HOME:+$JAVA_HOME/bin/java}
  java=${java:-$(command -v java)}
  python3 - "$action" "$cache" "$hapi_source" "$hapi_archive" "$hapi_revision" "$maven_version" "$java" "${BASH_SOURCE[0]}" <<'PYRECEIPT'
import hashlib,json,os,subprocess,sys
from pathlib import Path
mode,cache,source,war,revision,maven_version,java,recipe=sys.argv[1:]
cache,source,war=map(Path,(cache,source,war))
def digest(path):
 with Path(path).open('rb') as f:return hashlib.file_digest(f,'sha256').hexdigest()
def version(path):return subprocess.check_output([str(path),'-version'],stderr=subprocess.STDOUT,text=True).strip()
def tree(root):
 result={}
 for p in sorted(root.rglob('*')):
  relative=p.relative_to(root)
  if 'target' in relative.parts or '.git' in relative.parts:continue
  assert not p.is_symlink(), 'Linked source input'
  if p.is_file():result[str(relative)]={'sha256':digest(p),'mode':p.stat().st_mode & 0o777}
 return result
receipt=cache/('hapi-'+revision+'.build.json')
try:
 java=Path(java).resolve(strict=True);javac=java.with_name('javac')
 current={'schema_revision':1,'recipe_sha256':digest(recipe),'source_sha256':digest(cache/('hapi-'+revision+'.tar.gz')),
          'maven_sha256':digest(cache/('apache-maven-'+maven_version+'-bin.tar.gz')),
          'java':{'path':str(java),'sha256':digest(java),'version':version(java)},
          'javac':{'path':str(javac),'sha256':digest(javac),'version':version(javac)},
          'source_files':tree(source),'war_sha256':digest(war)}
 if mode=='verify':assert json.loads(receipt.read_text())==current,'Cached HAPI input/output identity changed'
 else:
  temp=receipt.with_suffix('.pending.json');temp.write_text(json.dumps(current,indent=2)+'\n');os.replace(temp,receipt)
except (OSError,ValueError,AssertionError,subprocess.SubprocessError) as e:
 print('HAPI cache needs a verified rebuild: '+type(e).__name__,file=sys.stderr);raise SystemExit(2)
PYRECEIPT
}

safe_extract() {
  python3 - "$1" "$2" "$3" <<'PYTAR'
import tarfile,sys
from pathlib import Path,PurePosixPath
archive,destination,expected=sys.argv[1:]
with tarfile.open(archive,'r:gz') as t:
 seen=set()
 for m in t.getmembers():
  p=PurePosixPath(m.name)
  assert p.parts and p.parts[0]==expected and not p.is_absolute() and '..' not in p.parts
  assert m.name not in seen and (m.isdir() or m.isfile());seen.add(m.name)
 t.extractall(destination,filter='data')
PYTAR
}

build_hapi() (
  # Serialize cache replacement. Cancellation removes only our staged build.
  [[ ! -L "$cache/.hapi.build.lock" ]] || die "Unsafe HAPI cache lock"
  exec {hapi_lock}> "$cache/.hapi.build.lock"
  flock "$hapi_lock"
  hapi_build_receipt verify && exit 0
  staging= previous= published=false
  cleanup_build() {
    local status=$?
    trap - EXIT
    if [[ -n $previous && -d $previous && $published != true ]]; then
      [[ ! -e $hapi_source ]] || rm -rf -- "$hapi_source"
      mv -- "$previous" "$hapi_source" || status=1
    fi
    [[ -z $staging ]] || rm -rf -- "$staging"
    exit "$status"
  }
  trap cleanup_build EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  local maven="$cache/apache-maven-$maven_version"
  verified_tar \
      "https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/$maven_version/apache-maven-$maven_version-bin.tar.gz" \
      4b7195b6a4f5c81af4c0212677a32ee8143643401bc6e1e8412e6b06ea82beac \
      "$cache/apache-maven-$maven_version-bin.tar.gz"

  verified_tar \
      "https://codeload.github.com/hapifhir/hapi-fhir-jpaserver-starter/tar.gz/$hapi_revision" \
      ac41a9845d5055fd2c2b084298713147124dae4451b7218da4aad929a4337791 \
      "$cache/hapi-$hapi_revision.tar.gz"
  local staged_source
  staging=$(mktemp -d "$cache/.hapi-build.XXXXXXXX")
  safe_extract "$cache/apache-maven-$maven_version-bin.tar.gz" "$staging" "apache-maven-$maven_version"
  maven="$staging/apache-maven-$maven_version"
  safe_extract "$cache/hapi-$hapi_revision.tar.gz" "$staging" "hapi-fhir-jpaserver-starter-$hapi_revision"
  staged_source="$staging/hapi-fhir-jpaserver-starter-$hapi_revision"

  printf 'Building pinned HAPI FHIR 7.6.0. See %s.\n' "$state/hapi-build.log" >&2
  (
    cd "$staged_source"
    "$maven/bin/mvn" -B -DskipTests -Pboot package spring-boot:repackage
  ) >"$state/hapi-build.log" 2>&1 ||
    die "HAPI build failed. See $state/hapi-build.log"
  [[ -f "$staged_source/target/ROOT.war" ]] || die "HAPI build did not produce ROOT.war"
  if [[ -e "$hapi_source" ]]; then
    previous="$staging/previous-source"
    mv -- "$hapi_source" "$previous"
  fi
  mv -- "$staged_source" "$hapi_source"
  hapi_build_receipt write || die "Cannot record verified HAPI build identity"
  published=true
  # Only this invocation's private staging tree is removed.
  rm -rf -- "$staging"
  staging=
)

hapi_pid() {
  local pid expected_port="${1:-}"
  [[ -f "$state/hapi.pid" ]] || return 1
  read -r pid <"$state/hapi.pid"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  local args
  args="$(ps -p "$pid" -o args=)" || return 1
  [[ "$args" == *"$hapi_archive"* && "$args" == *"--spring.datasource.url=jdbc:h2:file:$state/fhir "* ]] || return 1
  [[ -z "$expected_port" || "$args" == *"--server.port=$expected_port "* ]] || return 1
  printf '%s\n' "$pid"
}

wait_hapi() {
  local fhir_url="$1" ownership="${2:-external}"
  local attempt
  local direct=()
  if [[ "$ownership" == local ]]; then direct=(--noproxy '*'); fi
  for ((attempt=0;attempt<90;attempt++)); do
    if [[ "$ownership" == local && "$attempt" != 0 ]] && ! hapi_pid "$hapi_port" >/dev/null; then
      die "Owned HAPI exited before readiness. See $state/hapi.log."
    fi
    if curl -fsS --max-time 2 "${direct[@]}" -H 'Accept: application/fhir+json' "${fhir_url%/}/metadata" 2>/dev/null |
      jq -e '.fhirVersion == "4.0.1"' >/dev/null; then
      [[ "$ownership" != local ]] || hapi_pid "$hapi_port" >/dev/null ||
        die "FHIR response came without the owned HAPI process."
      return 0
    fi
    sleep 2
  done

  die "FHIR R4 metadata never became ready at $fhir_url. See $state/hapi.log for local HAPI."
}

require_free_hapi_port() {
  local probe=0
  command -v timeout >/dev/null || die "Install timeout to check the HAPI listener."
  timeout 2 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$hapi_port" 2>/dev/null || probe=$?
  [[ "$probe" == 1 ]] || die "HAPI port $hapi_port is occupied or could not be checked."
}

start_hapi() {
  if hapi_pid >/dev/null; then
    hapi_pid "$hapi_port" >/dev/null || die "This state directory owns HAPI on a different port."
    return 0
  fi
  require_free_hapi_port

  local java=java
  [[ -z "${JAVA_HOME:-}" ]] || java="$JAVA_HOME/bin/java"
  local javac
  javac="$(dirname "$java")/javac"
  if [[ "$java" == "java" ]]; then javac=javac; fi
  command -v "$java" >/dev/null && command -v "$javac" >/dev/null ||
    die "Install a full JDK and set JAVA_HOME or PATH."
  "$javac" -version 2>&1 | grep -Fqx 'javac 21.0.9' ||
    die "Activate the pinned JDK. Use mise install java@temurin-21.0.9+10 and set JAVA_HOME."
  "$java" -version 2>&1 | grep -Fq 'Temurin-21.0.9+10' || die "Activate Temurin JDK 21.0.9+10"
  if ! hapi_build_receipt verify; then
    build_hapi
  fi

  if ! hapi_pid >/dev/null; then
    require_free_hapi_port
    (
      cd "$state"
      nohup "$java" -Xms128m -Xmx1g -jar "$hapi_archive" \
        "--spring.datasource.url=jdbc:h2:file:$state/fhir" --server.address=127.0.0.1 --server.port="$hapi_port" \
        --hapi.fhir.fhir_version=R4 --hapi.fhir.allow_multiple_delete=false \
        </dev/null >"$state/hapi.log" 2>&1 &
      printf '%s\n' "$!" >"$state/hapi.pid"
    )
  fi
}

stop_hapi() {
  local pid attempt
  pid="$(hapi_pid)" || return 0
  kill -TERM "$pid" 2>/dev/null || true
  for ((attempt=0;attempt<30;attempt++)); do
    [[ "$(hapi_pid)" == "$pid" ]] || return 0
    sleep 1
  done
  if [[ "$(hapi_pid)" == "$pid" ]]; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
  for ((attempt=0;attempt<10;attempt++)); do
    [[ "$(hapi_pid)" == "$pid" ]] || return 0
    sleep 1
  done
  die "HAPI failed to stop"
}

print_env() {
  printf 'export DATABASE_URL=%q\n' "${DATABASE_URL:-$native_db_url}"
  printf 'export FHIR_BASE_URL=%q\n' "${FHIR_BASE_URL:-$native_fhir_url}"
}

[[ $# == 1 ]] || die "Specify one service command"
case "${1:-}" in
  start|postgres)
    for tool in curl jq shasum tar openssl python3 flock; do
      command -v "$tool" >/dev/null || die "Missing prerequisite: $tool"
    done
    validate_port "$pg_port"
    validate_port "$hapi_port"
    mkdir -p "$state" "$cache"
    state="$(cd "$state" && pwd)"
    cache="$(cd "$cache" && pwd)"
    for directory in "$state" "$cache"; do
      [[ ! -L $directory && -O $directory && $(stat -c %a "$directory") =~ ^[0-7][0145][0145]$ ]] || die "Use owned non-writable-by-others service directories"
    done
    hapi_source="$cache/hapi-fhir-jpaserver-starter-$hapi_revision"
    hapi_archive="$hapi_source/target/ROOT.war"
    [[ -n "${DATABASE_URL:-}" ]] || start_postgres
    if [[ "$1" == "start" ]]; then
      if [[ -n "${FHIR_BASE_URL:-}" ]]; then
        wait_hapi "$FHIR_BASE_URL"
      else
        start_hapi
        wait_hapi "$native_fhir_url" local
      fi
    fi
    print_env
    ;;
  restart-hapi)
    hapi_pid >/dev/null || die "No owned HAPI process in $state"
    stop_hapi
    start_hapi
    wait_hapi "$native_fhir_url" local
    ;;
  env)
    if [[ -z "${DATABASE_URL:-}" && -s "$state/pg.pass" ]]; then
      native_db_url="postgresql://med_fabric:$(cat "$state/pg.pass")@127.0.0.1:$pg_port/med_fabric_dev"
    fi
    print_env
    ;;
  status)
    if [[ -s "$state/pgdata/PG_VERSION" ]] &&
      "$(pg_bin)/pg_ctl" -D "$state/pgdata" status >/dev/null 2>&1; then
      printf '%s\n' 'PostgreSQL: running'
    else
      printf '%s\n' 'PostgreSQL: stopped'
    fi

    if hapi_pid "$hapi_port" >/dev/null; then
      if curl --noproxy '*' --max-time 2 -fsS "$native_fhir_url/metadata" 2>/dev/null |
        jq -e '.fhirVersion == "4.0.1"' >/dev/null; then
        printf '%s\n' 'HAPI R4: ready'
      else
        printf '%s\n' 'HAPI: starting'
      fi
    else
      printf '%s\n' 'HAPI: stopped'
    fi
    ;;
  stop)
    stop_hapi
    if [[ -s "$state/pgdata/PG_VERSION" ]]; then
      bin="$(pg_bin)"
      if "$bin/pg_ctl" -D "$state/pgdata" status >/dev/null; then
        "$bin/pg_ctl" -D "$state/pgdata" -m fast -w stop
      fi
    fi
    ;;
  *)
    die 'Usage: ops/local_services.sh start|postgres|status|env|restart-hapi|stop'
    ;;
esac
