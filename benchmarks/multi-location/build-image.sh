#!/usr/bin/env bash
# Incremental linux/amd64 build of an Open-Meteo checkout into a runnable image, sharing one Swift build cache.
# Usage: build-image.sh <checkout-dir> <image-tag> [git-rev, default HEAD]  (builds the committed tree of that rev)
# - Same flags as the upstream Dockerfile (ENABLE_PARQUET=TRUE MARCH_SKYLAKE=TRUE swift build -c release).
# - The Docker volume `om-swift-build` keeps /build (sources + .build). Only files whose CONTENT differs are copied,
#   so switching branches recompiles just the changed modules (minutes instead of ~25 min under Rosetta).
# - Builds are serialised with flock on the volume: run it via ~/.claude/heavy/heavy.sh; parallel callers wait their turn.
# - Copy to the VPS afterwards: docker save <tag> | gzip -1 | ssh <bench-host> 'gunzip | sudo docker load'
set -euo pipefail
REPO=$(cd "$1" && pwd); TAG=$2; REV=${3:-HEAD}
# Build the COMMITTED tree only (git archive): uncommitted files and nested worktrees never leak in.
SRC=$(mktemp -d /tmp/om-src.XXXXXX); git -C "$REPO" archive "$REV" | tar -x -C "$SRC"
SHA=$(git -C "$REPO" rev-parse --short "$REV")
BUILD_IMG=ghcr.io/open-meteo/docker-container-build:0.0.10
OUT=$(mktemp -d /tmp/om-art.XXXXXX)
docker volume create om-swift-build >/dev/null
docker run --rm --platform linux/amd64 -v "$SRC":/src:ro -v om-swift-build:/build -v "$OUT":/out "$BUILD_IMG" bash -euc '
exec 9>/build/.lock; flock 9
cd /src
# sync: copy changed files, delete files gone from the checkout (except .build and the lock)
find . -type f ! -path "./.build/*" ! -path "./.git/*" ! -path "./.swiftpm/*" | while read -r f; do
  if ! cmp -s "$f" "/build/$f"; then mkdir -p "/build/$(dirname "$f")"; cp "$f" "/build/$f"; fi
done
cd /build
find . -type f ! -path "./.build/*" ! -name .lock | while read -r f; do [ -e "/src/$f" ] || rm -f "$f"; done
ENABLE_PARQUET=TRUE swift package resolve
ENABLE_PARQUET=TRUE MARCH_SKYLAKE=TRUE swift build -c release
cp .build/release/openmeteo-api /out/
cp -r .build/release/SwiftTimeZoneLookup_SwiftTimeZoneLookup.resources /out/
cp -r Public /out/Public
'
cat > "$OUT/Dockerfile" <<'DOCKER'
FROM ghcr.io/open-meteo/docker-container-run:0.0.17
ENV ICU_TIMEZONE_FILES_DIR=/usr/share/zoneinfo-icu/44/le
RUN useradd --user-group --create-home --system --skel /dev/null --home-dir /app openmeteo
WORKDIR /app
COPY --chown=openmeteo:openmeteo openmeteo-api /app
RUN mkdir -p /app/Resources
COPY --chown=openmeteo:openmeteo SwiftTimeZoneLookup_SwiftTimeZoneLookup.resources /app/Resources/SwiftTimeZoneLookup_SwiftTimeZoneLookup.resources
COPY --chown=openmeteo:openmeteo Public /app/Public
RUN mkdir /app/data && chown openmeteo:openmeteo /app/data
VOLUME /app/data
USER openmeteo:openmeteo
ENTRYPOINT ["./openmeteo-api"]
CMD ["serve", "--env", "production", "--hostname", "0.0.0.0", "--port", "8080"]
DOCKER
docker build --platform linux/amd64 -q -t "$TAG" "$OUT"
rm -rf "$OUT" "$SRC"
echo "BUILT $TAG from $SHA"
