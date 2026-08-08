#!/usr/bin/env bash
# Runs ON THE ECS HOST as root (invoked via `sudo` by deploy.sh over ssh).
# Native (non-Docker) deploy: venv + systemd, reusing boluo's existing MySQL
# (Aliyun RDS, separate `xianyu` database) and Redis (127.0.0.1, separate db).
# Idempotent: safe to re-run on every deploy.
set -euo pipefail

APP_DIR=/opt/xianyu-auto-reply
SERVICE_USER=work
RELEASE_TAR=/tmp/xianyu-release.tar.gz
DOMAIN=xianyu.funnylink.net
LETSENCRYPT_EMAIL="${LETSENCRYPT_EMAIL:-359955725@qq.com}"
SERVICES=(xianyu-backend-web xianyu-websocket xianyu-scheduler)

if [ "$(id -u)" -ne 0 ]; then
  echo "must run as root (use sudo)" >&2
  exit 1
fi

# --- 1. System prerequisites ---
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y python3 python3-venv python3-pip build-essential python3-dev \
    curl ca-certificates fonts-liberation fonts-dejavu-core
elif command -v yum >/dev/null 2>&1; then
  yum install -y python3 python3-pip python3-devel gcc curl ca-certificates
else
  echo "no apt-get/yum found; install python3/venv manually and re-run" >&2
  exit 1
fi

# --- 2. Unpack release ---
echo "==> unpacking release to $APP_DIR"
mkdir -p "$APP_DIR"
tar xzf "$RELEASE_TAR" -C "$APP_DIR"
rm -f "$RELEASE_TAR"
chmod 600 "$APP_DIR/.env"
mkdir -p "$APP_DIR/static" "$APP_DIR/backups" \
  "$APP_DIR/backend-web/logs" "$APP_DIR/backend-web/static/uploads" \
  "$APP_DIR/websocket/logs" "$APP_DIR/websocket/browser_data" \
  "$APP_DIR/scheduler/logs"
chown -R "$SERVICE_USER":"$SERVICE_USER" "$APP_DIR"

# --- 3. venv + Python deps (as the service user, so caches/ownership line up) ---
echo "==> building venv + installing Python deps (this can take a few minutes on first run)"
su "$SERVICE_USER" -c "
  set -e
  cd '$APP_DIR'
  if [ ! -x venv/bin/python ]; then
    python3 -m venv venv
  fi
  venv/bin/pip install --upgrade pip
  venv/bin/python - <<'PYEOF'
import tomllib
deps = []
for svc in ('backend-web', 'websocket', 'scheduler'):
    with open(f'{svc}/pyproject.toml', 'rb') as f:
        deps += tomllib.load(f).get('project', {}).get('dependencies', [])
open('/tmp/xianyu-requirements.txt', 'w').write('\n'.join(dict.fromkeys(deps)))
PYEOF
  venv/bin/pip install --no-cache-dir -r /tmp/xianyu-requirements.txt
"
rm -f /tmp/xianyu-requirements.txt

# --- 4. Headless browser (Playwright/Patchright chromium) — best-effort ---
# backend-web + websocket need this for captcha handling; scheduler needs
# plain Playwright only. Browser download runs as the service user (so the
# cache lands under its $HOME with the right ownership); the system-library
# half needs root. Non-fatal: this project's own maintainers reverse-engineer
# a lot here, verify manually after first deploy if this step errors out.
echo "==> installing headless browser deps (best-effort)"
su "$SERVICE_USER" -c "cd '$APP_DIR' && venv/bin/python -m playwright install chromium" || \
  echo "    playwright browser download failed — check manually" >&2
su "$SERVICE_USER" -c "cd '$APP_DIR' && venv/bin/python -m patchright install chromium" || \
  echo "    patchright browser download failed — check manually" >&2
"$APP_DIR/venv/bin/python" -m playwright install-deps chromium || \
  echo "    playwright system deps install failed — check manually" >&2

# --- 5. systemd units ---
echo "==> installing systemd units"
for svc in "${SERVICES[@]}"; do
  cp "$APP_DIR/deploy/${svc}.service" "/etc/systemd/system/${svc}.service"
done
systemctl daemon-reload
for svc in "${SERVICES[@]}"; do
  systemctl enable "$svc"
done
# Start backend-web first and wait for it to actually report DB-connected
# before starting websocket/scheduler — on a fresh DB it runs table creation
# + column migrations (common/db/init_database.py) that can take longer than
# a fixed sleep, and websocket/scheduler querying xy_accounts mid-migration
# fails with "Unknown column" errors.
systemctl restart xianyu-backend-web
echo "==> waiting for backend-web to finish DB init"
for i in $(seq 1 60); do
  if curl -fsS --max-time 2 http://127.0.0.1:8089/health 2>/dev/null | grep -q '"database":"connected"'; then
    echo "    backend-web is up (waited ${i}s)"
    break
  fi
  sleep 1
done

systemctl restart xianyu-websocket
sleep 2
systemctl restart xianyu-scheduler

sleep 2
for svc in "${SERVICES[@]}"; do
  systemctl --no-pager --full status "$svc" || true
done

# --- 6. nginx reverse proxy + TLS ---
if ! command -v nginx >/dev/null 2>&1; then
  echo "nginx not found on PATH, but this deploy assumes it's already installed — skipping reverse-proxy setup" >&2
else
  NGINX_CONF=/etc/nginx/sites-enabled/xianyu
  if [ ! -s "$NGINX_CONF" ]; then
    echo "==> installing nginx site config at $NGINX_CONF"
    cp "$APP_DIR/deploy/nginx-xianyu.conf" "$NGINX_CONF"
    nginx -t
    systemctl reload nginx
  else
    echo "==> $NGINX_CONF already has content, leaving it as-is (empty it manually to re-template)"
  fi

  echo "==> checking DNS for $DOMAIN before requesting a certificate"
  RESOLVED_IP="$(getent ahosts "$DOMAIN" | awk '{print $1}' | head -1 || true)"
  PUBLIC_IP="$(curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null || true)"
  if [ -z "$RESOLVED_IP" ]; then
    echo "    could not resolve $DOMAIN yet — skipping certbot, config left on plain HTTP." >&2
  elif [ -n "$PUBLIC_IP" ] && [ "$RESOLVED_IP" != "$PUBLIC_IP" ]; then
    echo "    $DOMAIN resolves to $RESOLVED_IP but this host's public IP looks like $PUBLIC_IP — skipping certbot until DNS is fixed." >&2
  else
    if ! command -v certbot >/dev/null 2>&1; then
      echo "==> installing certbot"
      if command -v apt-get >/dev/null 2>&1; then
        apt-get install -y certbot python3-certbot-nginx
      elif command -v yum >/dev/null 2>&1; then
        (yum install -y epel-release || true)
        yum install -y certbot python3-certbot-nginx
      fi
    fi
    echo "==> requesting/renewing certificate for $DOMAIN"
    certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$LETSENCRYPT_EMAIL" --redirect --keep-until-expiring
  fi
fi

echo "==> done. tail logs with: journalctl -u xianyu-backend-web -u xianyu-websocket -u xianyu-scheduler -f"
