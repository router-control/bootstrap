#!/usr/bin/env bash
# Первоначальная идемпотентная установка Router Control на Ubuntu 24.04.
set -Eeuo pipefail

if (( EUID != 0 )); then
  echo "Запустите через root или sudo."
  exit 1
fi

LOG_FILE="/var/log/router-control-bootstrap.log"
touch "$LOG_FILE"
chmod 0600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
trap 'code=$?; echo; echo "ОШИБКА установки (код $code, строка $LINENO). Журнал: $LOG_FILE"; exit "$code"' ERR

APP_USER="router-control"
APP_ROOT="/opt/router-control"
REPO="router-control/router-control"
NODE_VERSION="22.15.1"
NODE_ROOT="/opt/router-control-node"
DOMAIN="${ROUTER_CONTROL_DOMAIN:-}"

USE_SSH=false
export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
if git ls-remote "git@github.com:$REPO.git" HEAD >/dev/null 2>&1; then
  USE_SSH=true
  echo "GitHub Deploy Key подтверждён, токен не требуется."
fi
if [[ "$USE_SSH" == "false" && -z "${GITHUB_TOKEN:-}" ]]; then
  read -r -s -p "Fine-grained GitHub token (Contents: Read): " GITHUB_TOKEN </dev/tty
  echo
fi
if [[ "$USE_SSH" == "false" ]]; then
  if [[ -z "$GITHUB_TOKEN" ]]; then
    echo "Токен обязателен для приватного репозитория."
    exit 1
  fi
  printf "Токен принят: начало %s, длина %s символов.\n" "${GITHUB_TOKEN:0:11}" "${#GITHUB_TOKEN}"
  if [[ "$GITHUB_TOKEN" != github_pat_* ]]; then
    echo "Ожидается fine-grained токен с префиксом github_pat_."
    exit 1
  fi
fi
if [[ -z "$DOMAIN" ]]; then
  read -r -p "Домен (оставьте пустым для доступа по IP): " DOMAIN </dev/tty
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y nginx postgresql postgresql-client rsync git curl build-essential certbot python3-certbot-nginx

if [[ ! -x "$NODE_ROOT/bin/node" ]] || [[ "$($NODE_ROOT/bin/node --version)" != "v$NODE_VERSION" ]]; then
  ARCHIVE="/tmp/router-control-node-$NODE_VERSION.tar.xz"
  CHECKSUMS="/tmp/router-control-node-$NODE_VERSION.sha256"
  curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-x64.tar.xz" -o "$ARCHIVE"
  curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt" -o "$CHECKSUMS"
  EXPECTED="$(awk -v file="node-v$NODE_VERSION-linux-x64.tar.xz" '$2 == file { print $1 }' "$CHECKSUMS")"
  ACTUAL="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
  [[ -n "$EXPECTED" && "$EXPECTED" == "$ACTUAL" ]] || { echo "Неверная контрольная сумма Node.js"; exit 1; }
  mkdir -p "$NODE_ROOT"
  tar -xJf "$ARCHIVE" -C "$NODE_ROOT" --strip-components=1
fi
ln -sf "$NODE_ROOT/bin/node" /usr/local/bin/node
ln -sf "$NODE_ROOT/bin/npm" /usr/local/bin/npm
ln -sf "$NODE_ROOT/bin/npx" /usr/local/bin/npx

id "$APP_USER" >/dev/null 2>&1 || useradd --system --home-dir "$APP_ROOT" --shell /usr/sbin/nologin "$APP_USER"
mkdir -p "$APP_ROOT"
if [[ ! -d "$APP_ROOT/.git" ]]; then
  if [[ "$USE_SSH" == "true" ]]; then
    git clone "git@github.com:$REPO.git" "$APP_ROOT"
  else
    ASKPASS="$(mktemp)"
    printf '#!/bin/sh\nprintf "%%s\\n" "$GITHUB_TOKEN"\n' > "$ASKPASS"
    chmod 0700 "$ASKPASS"
    GIT_ASKPASS="$ASKPASS" git clone "https://x-access-token@github.com/$REPO.git" "$APP_ROOT"
    rm -f "$ASKPASS"
  fi
fi
cd "$APP_ROOT"
git config --global --replace-all safe.directory "$APP_ROOT"
if [[ "$USE_SSH" == "true" ]]; then
  git remote set-url origin "git@github.com:$REPO.git"
else
  git remote set-url origin "https://github.com/$REPO.git"
  printf 'https://x-access-token:%s@github.com\n' "$GITHUB_TOKEN" > /root/.git-credentials
  chmod 0600 /root/.git-credentials
  git config --global credential.helper store
fi

systemctl enable --now postgresql nginx
DB_PASSWORD="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
GENERATED_DB_PASSWORD="$DB_PASSWORD"
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='router_control'" | grep -q 1; then
  sudo -u postgres psql -v ON_ERROR_STOP=1 -c "CREATE ROLE router_control LOGIN PASSWORD '$DB_PASSWORD'"
else
  DB_PASSWORD="$(sed -n 's#^DATABASE_URL=postgresql://router_control:\([^@]*\)@.*#\1#p' .env 2>/dev/null)"
  if [[ -z "$DB_PASSWORD" ]]; then
    DB_PASSWORD="$GENERATED_DB_PASSWORD"
    sudo -u postgres psql -v ON_ERROR_STOP=1 -c "ALTER ROLE router_control LOGIN PASSWORD '$DB_PASSWORD'"
  fi
fi
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='router_control'" | grep -q 1 || \
  sudo -u postgres createdb -O router_control router_control

ADMIN_CREATED=false
APP_URL="http://$DOMAIN"
[[ -n "$DOMAIN" ]] || APP_URL="http://$(hostname -I | awk '{print $1}')"
if [[ ! -s .env ]]; then
  ADMIN_CREATED=true
  AUTH_SECRET="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
  ENCRYPTION_KEY="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
  if [[ -z "${SEED_ADMIN_PASSWORD:-}" ]]; then
    SEED_ADMIN_PASSWORD="$(node -e 'process.stdout.write(require("crypto").randomBytes(18).toString("base64url"))')"
  fi
  umask 077
  cat > .env <<EOF
NODE_ENV=production
PORT=3005
NEXT_PUBLIC_APP_URL=$APP_URL
NEXT_PUBLIC_APP_VERSION=$(node -p 'require("./package.json").version')
DATABASE_URL=postgresql://router_control:$DB_PASSWORD@127.0.0.1:5432/router_control
AUTH_URL=$APP_URL
AUTH_SECRET=$AUTH_SECRET
ENCRYPTION_KEY=$ENCRYPTION_KEY
SEED_ADMIN_PASSWORD=$SEED_ADMIN_PASSWORD
GITHUB_REPO=$REPO
GITHUB_TOKEN=${GITHUB_TOKEN:-}
TRUSTED_PROXIES=127.0.0.1,::1
EOF
fi
chown -R "$APP_USER:$APP_USER" "$APP_ROOT"
chmod 0600 .env

npm ci
npm run prod:generate
npm run prod:migrate
npm run prod:seed
npm run prod:build
chown -R "$APP_USER:$APP_USER" "$APP_ROOT"
ROUTER_CONTROL_USER="$APP_USER" ROUTER_CONTROL_GROUP="$APP_USER" ROUTER_CONTROL_NODE=/usr/local/bin/node ./deploy/install-systemd.sh

cat > /etc/nginx/sites-available/router-control <<'EOF'
server {
    listen 80;
    listen [::]:80;
    server_name ROUTER_CONTROL_SERVER_NAME;
    client_max_body_size 50m;
    location / {
        proxy_pass http://127.0.0.1:3005;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 75s;
    }
}
EOF
sed -i "s/ROUTER_CONTROL_SERVER_NAME/${DOMAIN:-_}/" /etc/nginx/sites-available/router-control
ln -sfn /etc/nginx/sites-available/router-control /etc/nginx/sites-enabled/router-control
nginx -t
systemctl reload nginx
curl --fail --silent http://127.0.0.1:3005/api/health-check

echo
echo "============================================================"
echo "Router Control установлен и health-check пройден."
echo "Адрес: ${APP_URL}"
echo "Журнал установки: $LOG_FILE"
if [[ "$ADMIN_CREATED" == "true" ]]; then
  echo "Email администратора: admin@router-control.local"
  echo "Пароль администратора: $SEED_ADMIN_PASSWORD"
  echo "После входа измените почту и пароль в профиле."
else
  echo "Используйте существующую учётную запись администратора."
fi
echo "============================================================"
