# Sourced by the other scripts. Run as root (chroot, bind mounts). Layout under $OMK (default /var/tmp/omk):
#   rootfs-run/  rootfs-build/   runtime and build images (oci-pull.py), entered with chroot
#   data/                         the Open-Meteo data directory (bind it or symlink it here; mounted read-only at /data)
#   repo/ buildtree/              git clone, and the build tree with its persistent .build cache (bind at /build)
#   bin/<name>/                   built binaries: openmeteo-api + Resources/ + Public/ + data -> /data, REV
#   inst/<name>.{pid,port,cpus,log,desc}  running API instances (pid = the server process)
#   results/<run>/                A/B outputs
set -euo pipefail
OMK=${OMK:-/var/tmp/omk}
KITVM="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNFS="$OMK/rootfs-run"
BUILDFS="$OMK/rootfs-build"
mkdir -p "$OMK"/{bin,inst,results,locks,logs}

# bind <src> <dst> [ro]: idempotent bind mount
bind() {
  mkdir -p "$2"
  mountpoint -q "$2" || mount --bind "$1" "$2"
  if [ "${3:-}" = ro ]; then mount -o remount,bind,ro "$2" 2>/dev/null || true; fi
}

# prep_rootfs <rootfs>: /proc /dev /sys, DNS, and /tmp inside the rootfs
prep_rootfs() {
  local r=$1
  [ -f "$r/.oci-image" ] || { echo "missing $r (run setup.sh)" >&2; exit 1; }
  mountpoint -q "$r/proc" || mount --rbind /proc "$r/proc"
  mountpoint -q "$r/dev" || mount --rbind /dev "$r/dev"
  mountpoint -q "$r/sys" || mount --rbind /sys "$r/sys"
  cp -f /etc/resolv.conf "$r/etc/resolv.conf" 2>/dev/null || true
  mkdir -p "$r/tmp" && chmod 1777 "$r/tmp"
}
