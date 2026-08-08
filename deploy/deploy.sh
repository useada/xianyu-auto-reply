#!/usr/bin/env bash
# Local orchestrator: builds the frontend, packages the Python source tree
# (deps get installed ON the server — can't cross-build a Linux venv from
# Windows), ships it to the ECS host, and runs deploy/provision_remote.sh
# there to build the venv, install the headless browser, and (re)start the
# three systemd services + nginx/TLS.
#
# Run from Git Bash on the dev machine:
#   bash deploy/deploy.sh
#
# Reads connection info from ecs.txt (IP/Port/User) and secrets from
# .env.prod at the repo root — neither file is committed (see .gitignore).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ECS_FILE="$ROOT_DIR/ecs.txt"
ENV_PROD_FILE="$ROOT_DIR/.env.prod"
[ -f "$ECS_FILE" ] || { echo "missing $ECS_FILE (need IP/Port/User)" >&2; exit 1; }
[ -f "$ENV_PROD_FILE" ] || { echo "missing $ENV_PROD_FILE" >&2; exit 1; }

REMOTE_HOST="$(grep -oP '(?<=^IP:\s).+' "$ECS_FILE" | tr -d '\r')"
REMOTE_PORT="$(grep -oP '(?<=^Port:\s).+' "$ECS_FILE" | tr -d '\r')"
REMOTE_USER="$(grep -oP '(?<=^User:\s).+' "$ECS_FILE" | tr -d '\r')"
: "${REMOTE_HOST:?could not parse IP from $ECS_FILE}"
: "${REMOTE_PORT:?could not parse Port from $ECS_FILE}"
: "${REMOTE_USER:?could not parse User from $ECS_FILE}"

DIST_DIR="$ROOT_DIR/dist"
RELEASE_DIR="$DIST_DIR/release"

# ssh takes the port as -p, scp takes it as -P (uppercase).
SSH_OPTS=(-p "$REMOTE_PORT")
SCP_OPTS=(-P "$REMOTE_PORT")

echo "==> [1/4] building frontend (npm ci && npm run build)"
(cd "$ROOT_DIR/frontend" && npm ci --no-audit --no-fund && npm run build)

echo "==> [2/4] staging release payload"
rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR/frontend"
for d in common backend-web websocket scheduler launcher deploy; do
  cp -r "$ROOT_DIR/$d" "$RELEASE_DIR/$d"
done
cp -r "$ROOT_DIR/frontend/dist" "$RELEASE_DIR/frontend/dist"
cp "$ENV_PROD_FILE" "$RELEASE_DIR/.env"
# strip dev/build clutter that shouldn't ship (bytecode caches, egg-info,
# any local logs/venv that happened to exist in the source tree)
find "$RELEASE_DIR" -type d \( -name '__pycache__' -o -name '*.egg-info' -o -name 'logs' -o -name 'venv' -o -name '.venv' \) -prune -exec rm -rf {} +
tar czf "$DIST_DIR/xianyu-release.tar.gz" -C "$RELEASE_DIR" .

echo "==> [3/4] uploading release + provision script to $REMOTE_USER@$REMOTE_HOST:$REMOTE_PORT (you'll be asked for the SSH password a couple of times)"
scp "${SCP_OPTS[@]}" "$DIST_DIR/xianyu-release.tar.gz" "$REMOTE_USER@$REMOTE_HOST:/tmp/xianyu-release.tar.gz"
scp "${SCP_OPTS[@]}" "$ROOT_DIR/deploy/provision_remote.sh" "$REMOTE_USER@$REMOTE_HOST:/tmp/xianyu-provision_remote.sh"

echo "==> [4/4] provisioning remote host (venv + deps + browser + systemd + nginx/TLS)"
ssh "${SSH_OPTS[@]}" -t "$REMOTE_USER@$REMOTE_HOST" \
  "chmod +x /tmp/xianyu-provision_remote.sh && sudo /tmp/xianyu-provision_remote.sh && rm -f /tmp/xianyu-provision_remote.sh"

echo "==> deploy complete"
