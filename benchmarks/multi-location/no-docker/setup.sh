#!/bin/bash
# setup.sh: one-time set-up (idempotent). Pulls the upstream runtime and build images as plain root filesystems (no
# Docker daemon needed), the same bases as the upstream Dockerfile. Put or bind the data directory at $OMK/data yourself.
source "$(dirname "$0")/common.sh"
t0=$(date +%s)
python3 -I "$KITVM/oci-pull.py" ghcr.io/open-meteo/docker-container-run:0.0.17 "$RUNFS" &
python3 -I "$KITVM/oci-pull.py" ghcr.io/open-meteo/docker-container-build:0.0.10 "$BUILDFS" &
wait
[ -d "$OMK/data" ] || echo "note: $OMK/data does not exist yet (bind or symlink your data directory there)"
echo "setup done in $(( $(date +%s) - t0 )) s"
