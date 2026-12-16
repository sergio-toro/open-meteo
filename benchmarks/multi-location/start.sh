#!/bin/bash
# DATA_DIR=<dir> start.sh <name> <image> [extra docker args]: bench API, read-only data, 127.0.0.1 only, capped CPU. Prints the URL.
set -e; n=$1; img=$2; shift 2
sudo docker rm -f "$n" >/dev/null 2>&1 || true
sudo docker run -d --name "$n" --cpus 2 --cpu-shares 128 -p 127.0.0.1::8080 -e CACHE_SIZE=1MB -e CACHE_FILE=/tmp/cache.bin "$@" \
  -v "${DATA_DIR:?set DATA_DIR to the local .om data directory}":/app/data:ro "$img" serve --env production --hostname 0.0.0.0 --port 8080 >/dev/null
p=$(sudo docker port "$n" 8080 | head -1 | cut -d: -f2)
for i in $(seq 60); do curl -fs "http://127.0.0.1:$p/v1/forecast?latitude=42&longitude=2&hourly=temperature_2m&models=icon_seamless" >/dev/null && break; sleep 1; done
echo "127.0.0.1:$p"
