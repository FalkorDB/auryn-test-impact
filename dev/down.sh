#!/usr/bin/env bash
# Stop the dev FalkorDB and drop its data.
docker rm -f auryn-dev-falkordb >/dev/null 2>&1 || true
docker network rm auryn-dev >/dev/null 2>&1 || true
echo "dev FalkorDB removed"
