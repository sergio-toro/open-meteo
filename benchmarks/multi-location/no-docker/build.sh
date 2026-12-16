#!/bin/bash
# build.sh <rev> <name> [--test <filter>] : build a git rev (sha, tag or branch) of $OMK_REPO_URL in the
# build rootfs, same flags as the upstream Dockerfile (ENABLE_PARQUET=TRUE MARCH_SKYLAKE=TRUE swift build -c release).
# One build tree with a persistent .build cache: only files whose content differs are copied in, so switching revs
# recompiles only what changed. The result goes to $OMK/bin/<name>/ (binary + Resources + Public + data symlink + REV).
# --test <filter>: run `swift test --filter <filter>` (debug build, same tree) instead of the release build.
source "$(dirname "$0")/common.sh"
REV=${1:?rev}; NAME=${2:?name}; shift 2
TEST=""; [ "${1:-}" = --test ] && TEST=${2:?filter}
REPO_URL=${OMK_REPO_URL:-https://github.com/open-meteo/open-meteo.git}
exec 9>"$OMK/locks/cpu"; flock 9   # builds and A/B runs never overlap
t0=$(date +%s)
if [ ! -d "$OMK/repo/.git" ]; then git clone -q "$REPO_URL" "$OMK/repo"; fi
git -C "$OMK/repo" fetch -q --tags --force origin '+refs/heads/*:refs/remotes/origin/*'
SHA=$(git -C "$OMK/repo" rev-parse --verify -q "origin/$REV^{commit}" || git -C "$OMK/repo" rev-parse --verify "$REV^{commit}")
SRC=$(mktemp -d "$OMK/src.XXXXXX"); git -C "$OMK/repo" archive "$SHA" | tar -x -C "$SRC"
T="$OMK/buildtree"; mkdir -p "$T"
( cd "$SRC"; find . -type f | while read -r f; do
    if ! cmp -s "$f" "$T/$f"; then mkdir -p "$T/$(dirname "$f")"; cp "$f" "$T/$f"; fi; done )
( cd "$T"; find . -type f ! -path "./.build/*" ! -path "./.swiftpm/*" | while read -r f; do [ -e "$SRC/$f" ] || rm -f "$f"; done )
rm -rf "$SRC"
prep_rootfs "$BUILDFS"
bind "$T" "$BUILDFS/build"
J=${OMK_BUILD_JOBS:-$(getconf _NPROCESSORS_ONLN)}
if [ -n "$TEST" ]; then
  chroot "$BUILDFS" /bin/bash -lc "cd /build && ENABLE_PARQUET=TRUE swift package resolve && ENABLE_PARQUET=TRUE MARCH_SKYLAKE=TRUE swift test -j $J --filter '$TEST'"
  echo "TEST $TEST on $SHA done in $(( $(date +%s) - t0 )) s"; exit 0
fi
chroot "$BUILDFS" /bin/bash -lc "cd /build && ENABLE_PARQUET=TRUE swift package resolve && ENABLE_PARQUET=TRUE MARCH_SKYLAKE=TRUE swift build -c release -j $J"
O="$OMK/bin/$NAME"; rm -rf "$O.new"; mkdir -p "$O.new/Resources"
cp "$T/.build/release/openmeteo-api" "$O.new/"
cp -r "$T/.build/release/SwiftTimeZoneLookup_SwiftTimeZoneLookup.resources" "$O.new/Resources/"
cp -r "$T/Public" "$O.new/Public"
ln -s /data "$O.new/data"
echo "$REV $SHA" > "$O.new/REV"
rm -rf "$O" && mv "$O.new" "$O"
echo "BUILT $NAME = $REV ($SHA) in $(( $(date +%s) - t0 )) s"
