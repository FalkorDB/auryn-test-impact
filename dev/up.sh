#!/usr/bin/env bash
# Start the dev FalkorDB (standing in for the cloud one) on a Docker network act's jobs join.
# Reachable from jobs as falkordb:6379 and from this machine as localhost:6390.
set -euo pipefail
docker network inspect auryn-dev >/dev/null 2>&1 || docker network create auryn-dev >/dev/null
if ! docker ps --format '{{.Names}}' | grep -qx auryn-dev-falkordb; then
  docker rm -f auryn-dev-falkordb >/dev/null 2>&1 || true
  docker run -d --name auryn-dev-falkordb --network auryn-dev --network-alias falkordb \
    -p 6390:6379 falkordb/falkordb:latest >/dev/null
fi
echo "FalkorDB up: falkordb:6379 inside jobs, localhost:6390 here"
