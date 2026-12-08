#!/usr/bin/env bash
# Cheap readiness check only. Never starts services, builds candidates or fills disks.
set -euo pipefail
umask 077
suite=${1:?Expected suite}
preview=${2:-isolated}
artifacts=${3:-}
volume=${4:-}
root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"

if [[ "$suite" == selected ]]; then
  shift
  exec python3 "$root/build_support/host_inputs.py" preflight --root "$root" --repo med_fabric "$@"
fi

if [[ "$suite" == browser ]]; then
  if ! (cd ops && node -e 'const {chromium}=require("playwright"); (async()=>{const browser=await chromium.launch();await browser.close()})().catch(error=>{console.error(error.message);process.exit(1)})'); then
    echo 'Playwright Chromium must launch on this host. In the Fabric checkout run:' >&2
    echo '  npm ci --prefix ops && npm exec --prefix ops -- playwright install chromium' >&2
    echo 'If Chromium reports missing shared libraries, provision those host libraries before rerunning.' >&2
    exit 2
  fi
  exit 0
fi

failures=0
required=(elixir mix python3 node npm cc make pkg-config jq curl openssl flock setsid timeout findmnt)
[[ -n ${MED_FABRIC_PG_BINDIR:-} ]] || required+=(pg_config)
[[ "$suite" != all && "$suite" != host ]] || required+=(docker)
[[ "$preview" == off ]] || required+=(turnserver)
for tool in "${required[@]}"; do
  if ! command -v "$tool" >/dev/null; then
    printf 'UNAVAILABLE %s\n' "$tool" >&2
    case "$tool" in
      elixir|mix|node|npm) echo 'Install the versions in .tool-versions and put their executables on PATH.' >&2 ;;
      docker) echo 'Provide the Docker CLI and access to a local Docker daemon.' >&2 ;;
      pg_config) echo 'Install the PostgreSQL 18 server and development tools; put pg_config on PATH.' >&2 ;;
      turnserver) echo 'Provide coturn: put turnserver on PATH or use the release runner --turnserver option.' >&2 ;;
      *) printf 'Provision %s on the Linux qualification host and put it on PATH.\n' "$tool" >&2 ;;
    esac
    failures=$((failures + 1))
  fi
done
((failures == 0)) || exit 2
export PATH="${MED_FABRIC_PG_BINDIR:-$(pg_config --bindir)}:$PATH"
for tool in initdb pg_ctl postgres psql createdb; do
  command -v "$tool" >/dev/null || { printf 'UNAVAILABLE PostgreSQL %s\n' "$tool" >&2; exit 2; }
done
initdb --version | grep -Eq '^initdb \(PostgreSQL\) 18\.' || {
  echo 'PostgreSQL 18 server tools are required. Select a PostgreSQL 18 pg_config on PATH.' >&2
  initdb --version >&2; exit 2;
}
source build_support/receipt_fixture.sh
medex_receipt_fixture "$root/apps/exam/test/fixtures/receipt_vectors_v3.json"
elixir --version
python3 --version
node --version
cc --version
opus=${MED_EX_OPUS_TARBALL:-}
[[ "$opus" == /* && -f "$opus" && ! -L "$opus" ]] || {
  echo 'Set MED_EX_OPUS_TARBALL to the absolute verified opus-1.5.2 archive before long qualification.' >&2; exit 2;
}
[[ "$(sha256sum "$opus" | cut -d' ' -f1)" == 65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1 ]] || {
  echo 'Pinned Opus archive checksum differs. Supply the original opus-1.5.2.tar.gz (SHA-256 65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1).' >&2; exit 2;
}
if [[ -n "$volume" ]]; then
  [[ -d "$volume" && -O "$volume" && -w "$volume" && ! -L "$volume" ]] || {
    echo 'Use an owned writable existing volume directory.' >&2; exit 2;
  }
  [[ "$(findmnt -T "$volume" -no FSTYPE)" == ext4 ]] || {
    echo 'Soaks require ext4. Set --volume to an owned writable directory on an ext4 filesystem.' >&2; exit 2;
  }
  df -Pk -- "$volume"
fi
[[ "$suite" != soak || -n "$volume" ]] || { echo 'Soak preflight requires --volume.' >&2; exit 2; }
if [[ "$suite" == all || "$suite" == host ]]; then
  if [[ "$suite" == host ]]; then
    if [[ -n ${DOCKER_CONTEXT:-} ]]; then
      endpoint=$(docker context inspect "$DOCKER_CONTEXT" --format '{{.Endpoints.docker.Host}}') || exit 2
    elif [[ -n ${DOCKER_HOST:-} ]]; then
      endpoint=$DOCKER_HOST
    else
      endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}') || exit 2
    fi
    [[ "$endpoint" == unix://* ]] || {
      echo 'Qualification uses loopback services. Select a local Docker context with a Unix socket.' >&2
      exit 2
    }
    docker version --format 'Docker server {{.Server.Version}}' || {
      echo 'Start the local Docker daemon and grant the qualification user access.' >&2
      exit 2
    }
  fi
  hapi=hapiproject/hapi@sha256:4771a178e764896c83881c1b3a52bd487e53d06e1acc3653ea0db0c6f6b2b8a1
  docker image inspect "$hapi" >/dev/null || {
    printf 'HAPI image is missing. Provision it on the local daemon before qualification:\n  docker pull %s\n' "$hapi" >&2
    exit 2
  }
fi
if [[ "$suite" != host && ( "$suite" != soak || "$preview" != off ) ]]; then
  bash ops/qc_preflight.sh browser
fi
if [[ "$suite" == host ]]; then
  printf 'Preflight PASS: tools and host fixtures.\n'
  exit 0
fi
[[ -n "$artifacts" ]] || { echo 'Supply the exact six-archive manifest for release preflight.' >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/fabric-preflight.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
elixir ops/detached_artifacts.exs inputs build_support/release_matrix.json "$artifacts" "${MF_RELEASE_EXPECTATIONS:?Supply independent release expectations}" "$work/inputs.json"
registry=$(mix hex.repo show hexpm --url)
elixir ops/detached_artifacts.exs registry "$work/inputs.json" "$registry" "$work/registry.json"
printf 'Preflight PASS: tools, fixtures, exact archives and registry origin; no services started.\n'
