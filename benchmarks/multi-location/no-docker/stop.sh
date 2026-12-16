#!/bin/bash
# stop.sh <instance>|--all: stop kit API instances (the server pid of each).
source "$(dirname "$0")/common.sh"
if [ "${1:?instance or --all}" = --all ]; then set -- $(ls "$OMK/inst" 2>/dev/null | sed -n 's/\.pid$//p'); fi
for I in "$@"; do
  p=$(cat "$OMK/inst/$I.pid" 2>/dev/null || true)
  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
    kill "$p"; for _ in $(seq 10); do kill -0 "$p" 2>/dev/null || break; sleep 1; done
    kill -9 "$p" 2>/dev/null || true
  fi
  rm -f "$OMK/inst/$I".{pid,port,cpus,desc}
done
