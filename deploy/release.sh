#!/usr/bin/env bash
set -euo pipefail
cd "$HOME/wildwebcam"
[[ ${SSH_ORIGINAL_COMMAND:-} =~ ^deploy\ ([0-9a-f]{40})$ ]] || exit 64
revision=${BASH_REMATCH[1]}
exec 9>.release.lock
flock -w 90 9
# Authenticate with a read-only, job-scoped token, never the server's Docker credentials.
export DOCKER_CONFIG
DOCKER_CONFIG=$(mktemp -d)
trap 'rm -rf "$DOCKER_CONFIG"' EXIT
docker login ghcr.io --username wildprogrammer1000 --password-stdin
export TAG=$revision
docker compose pull web
if ! docker compose up -d --wait --wait-timeout 75; then
  if [[ -s current ]]; then
    TAG=$(cat current) docker compose up -d --wait --wait-timeout 75
  fi
  exit 1
fi
echo "$revision" > current
