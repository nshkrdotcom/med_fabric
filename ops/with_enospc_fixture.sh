#!/usr/bin/env bash
set -euo pipefail
umask 077
if [[ ${1:-} == --check && $# == 1 ]]; then
  for tool in sudo losetup mount umount findmnt fallocate mkfs.ext4 jq stat; do
    command -v "$tool" >/dev/null || { printf 'Missing disk-full prerequisite: %s\n' "$tool" >&2; exit 2; }
  done
  sudo -n losetup --find >/dev/null || { echo 'Disk-full setup needs noninteractive sudo and a free loop device.' >&2; exit 2; }
  exit 0
fi
(($# >= 2)) || { echo 'Usage: with_enospc_fixture.sh PRIVATE_EVIDENCE_DIR COMMAND [ARG ...]' >&2; exit 2; }
[[ -d "$1" && ! -L "$1" && -O "$1" && $(stat -c %a "$1") == 700 ]] || {
  echo 'Disk-full setup needs a private owned evidence directory (mode 0700).' >&2
  exit 2
}
evidence=$(realpath -e -- "$1")
shift
bash "$0" --check
work=$(mktemp -d "$evidence/enospc.XXXXXXXX")
image="$work/disk.img"
mountpoint="$work/mount"
loop=
owns_loop() {
  [[ $(sudo -n losetup --list --noheadings --raw -O BACK-FILE "$loop") == "$image" ]]
}
cleanup() {
  local status=$? source
  trap - EXIT
  source=$(findmnt -rn -M "$mountpoint" -o SOURCE || :)
  if [[ -n $source ]]; then
    if [[ -n $loop && $source == "$loop" ]] && owns_loop; then
      sudo -n umount -- "$mountpoint" || {
        printf 'Could not unmount %s (device %s, image %s)\n' "$mountpoint" "$loop" "$image" >&2
        exit 1
      }
    else
      printf 'Unexpected mount at %s, source %s\n' "$mountpoint" "$source" >&2
      exit 1
    fi
  fi
  if [[ -n $loop ]]; then
    if ! owns_loop || ! sudo -n losetup -d "$loop"; then
      printf 'Could not detach %s for %s\n' "$loop" "$image" >&2
      exit 1
    fi
  fi
  rm -f -- "$image"
  if [[ -d $mountpoint ]]; then rmdir -- "$mountpoint"; fi
  rmdir -- "$work" || exit 1
  printf 'Removed disposable fixture %s\n' "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -m 0700 -- "$mountpoint"
fallocate -l 64M -- "$image"
mkfs.ext4 -q -F -b 4096 -- "$image"
loop=$(sudo -n losetup --find --show --nooverlap -- "$image")
[[ $loop =~ ^/dev/loop[0-9]+$ ]] && owns_loop
sudo -n mount -t ext4 -o nosuid,nodev,noexec,nodelalloc -- "$loop" "$mountpoint"
[[ $(findmnt -rn -M "$mountpoint" -o SOURCE,FSTYPE) == "$loop ext4" ]]
[[ $(stat -f -c %S -- "$mountpoint") == 4096 ]]
sudo -n chown -- "$(id -u):$(id -g)" "$mountpoint"
chmod 0700 -- "$mountpoint"
jq -n --arg mount "$mountpoint" --arg source "$loop" \
  '{schema:"medex.enospc_fixture.v2", $mount, $source, max_fill_bytes:134217728}' \
  >"$mountpoint/.med-ex-enospc-fixture.json"
export MED_EX_ENOSPC_ROOT="$mountpoint"
printf 'Using %s mounted at %s\n' "$loop" "$mountpoint"
"$@"
