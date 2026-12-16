#!/bin/bash
# serve.sh <instance> <bin-name> <cpus> <port> [VAR=value ...]: start `openmeteo-api serve` from $OMK/bin/<bin-name> in
# the runtime rootfs (chroot), $OMK/data read-only at /data (the binary dir has data -> /data, so the default ./data/
# applies as in the Docker image), bound to 127.0.0.1:<port>, pinned with taskset to <cpus> (e.g. 1,5 = one physical
# core with its SMT sibling). $OMK/inst/<instance>.pid is the server pid (the exec chain keeps it): ombench.py reads
# its CPU from /proc/<pid>/task/*/schedstat.
# Same env as ../start.sh (CACHE_SIZE=1MB, CACHE_FILE=/tmp/cache-<instance>.bin) plus the extra VAR=value args.
source "$(dirname "$0")/common.sh"
I=${1:?instance}; B=${2:?bin}; CPUS=${3:?cpus}; PORT=${4:?port}; shift 4
[ -x "$OMK/bin/$B/openmeteo-api" ] || { echo "no binary $OMK/bin/$B" >&2; exit 1; }
"$KITVM/stop.sh" "$I" >/dev/null 2>&1 || true
# Vapor binds with SO_REUSEPORT: a leftover server on the same port would silently share the requests
if ss -ltnH "sport = :$PORT" | grep -q .; then echo "port $PORT already in use (leftover instance?): $(ss -ltnpH "sport = :$PORT")" >&2; exit 1; fi
prep_rootfs "$RUNFS"
bind "$OMK/data" "$RUNFS/data" ro
bind "$OMK/bin" "$RUNFS/omk/bin" ro
ENVV=(ICU_TIMEZONE_FILES_DIR=/usr/share/zoneinfo-icu/44/le CACHE_SIZE=1MB "CACHE_FILE=/tmp/cache-$I.bin" "$@")
setsid -f bash -c 'echo $$ > "$1"; shift; exec "$@"' _ "$OMK/inst/$I.pid" \
  taskset -c "$CPUS" chroot "$RUNFS" /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/tmp "${ENVV[@]}" \
  /bin/sh -c "cd /omk/bin/$B && exec ./openmeteo-api serve --env production --hostname 127.0.0.1 --port $PORT" \
  > "$OMK/inst/$I.log" 2>&1 < /dev/null
echo "$PORT" > "$OMK/inst/$I.port"; echo "$CPUS" > "$OMK/inst/$I.cpus"; echo "$B ${ENVV[*]}" > "$OMK/inst/$I.desc"
for _ in $(seq 120); do
  curl -fs "http://127.0.0.1:$PORT/v1/forecast?latitude=42&longitude=2&hourly=temperature_2m&models=icon_seamless" >/dev/null && { echo "127.0.0.1:$PORT"; exit 0; }
  sleep 1
done
echo "instance $I did not answer on $PORT; log:" >&2; tail -20 "$OMK/inst/$I.log" >&2; exit 1
