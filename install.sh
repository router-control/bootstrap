#!/usr/bin/env bash
# Первоначальная идемпотентная установка Router Control на Ubuntu 24.04 из GitHub Release artifact.
set -Eeuo pipefail
umask 022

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
APP_ROOT="${ROUTER_CONTROL_APP_ROOT:-/opt/router-control}"
REPO="${GITHUB_REPO:-router-control/router-control}"
NODE_VERSION="22.15.1"
NODE_ROOT="/opt/router-control-node"
DOMAIN="${ROUTER_CONTROL_DOMAIN:-}"
RELEASE_TAG="${ROUTER_CONTROL_RELEASE_TAG:-}"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y nginx postgresql postgresql-client rsync git curl ca-certificates xz-utils build-essential certbot python3-certbot-nginx

NODE_ARCH="$(dpkg --print-architecture)"
case "$NODE_ARCH" in
  amd64) NODE_ARCH="x64" ;;
  arm64) NODE_ARCH="arm64" ;;
  *) echo "Неподдерживаемая архитектура CPU: $NODE_ARCH"; exit 1 ;;
esac

if [[ ! -x "$NODE_ROOT/bin/node" ]] || [[ "$($NODE_ROOT/bin/node --version)" != "v$NODE_VERSION" ]]; then
  ARCHIVE="/tmp/router-control-node-$NODE_VERSION.tar.xz"
  CHECKSUMS="/tmp/router-control-node-$NODE_VERSION.sha256"
  curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-$NODE_ARCH.tar.xz" -o "$ARCHIVE"
  curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt" -o "$CHECKSUMS"
  EXPECTED="$(awk -v file="node-v$NODE_VERSION-linux-$NODE_ARCH.tar.xz" '$2 == file { print $1 }' "$CHECKSUMS")"
  ACTUAL="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
  [[ -n "$EXPECTED" && "$EXPECTED" == "$ACTUAL" ]] || { echo "Неверная контрольная сумма Node.js"; exit 1; }
  mkdir -p "$NODE_ROOT"
  tar -xJf "$ARCHIVE" -C "$NODE_ROOT" --strip-components=1
fi
ln -sf "$NODE_ROOT/bin/node" /usr/local/bin/node
ln -sf "$NODE_ROOT/bin/npm" /usr/local/bin/npm
ln -sf "$NODE_ROOT/bin/npx" /usr/local/bin/npx
export PATH="/usr/local/bin:$PATH"

if [[ -z "${GITHUB_TOKEN:-}" && -z "${DEPLOY_ARTIFACT_PATH:-}" && -f "$APP_ROOT/shared/.env" ]]; then
  GITHUB_TOKEN="$(node -e 'const fs=require("fs"),u=require("util");process.stdout.write(u.parseEnv(fs.readFileSync(process.argv[1],"utf8")).GITHUB_TOKEN||"")' "$APP_ROOT/shared/.env")"
fi
if [[ -z "${GITHUB_TOKEN:-}" && -z "${DEPLOY_ARTIFACT_PATH:-}" ]]; then
  read -r -s -p "Fine-grained GitHub token (Contents: Read) для скачивания Release artifact: " GITHUB_TOKEN </dev/tty
  echo
fi
if [[ -z "${GITHUB_TOKEN:-}" && -z "${DEPLOY_ARTIFACT_PATH:-}" ]]; then
  echo "Токен обязателен для приватного GitHub Release artifact (либо задайте DEPLOY_ARTIFACT_PATH)."
  exit 1
fi
export GITHUB_TOKEN

if [[ -z "$DOMAIN" ]]; then
  read -r -p "Домен (оставьте пустым для доступа по IP): " DOMAIN </dev/tty
fi

id "$APP_USER" >/dev/null 2>&1 || useradd --system --home-dir "$APP_ROOT" --shell /usr/sbin/nologin "$APP_USER"
mkdir -p "$APP_ROOT/shared" "$APP_ROOT/releases" "$APP_ROOT/staging" "$APP_ROOT/runner"
chown root:root "$APP_ROOT" "$APP_ROOT/releases" "$APP_ROOT/staging" "$APP_ROOT/runner"

systemctl enable --now postgresql nginx
GENERATED_DB_PASSWORD="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
DB_PASSWORD="$GENERATED_DB_PASSWORD"
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='router_control'" | grep -q 1; then
  sudo -u postgres psql -v ON_ERROR_STOP=1 -c "CREATE ROLE router_control LOGIN PASSWORD '$DB_PASSWORD'"
else
  EXISTING_URL="$(sed -n 's#^DATABASE_URL=postgresql://router_control:\([^@]*\)@.*#\1#p' "$APP_ROOT/shared/.env" 2>/dev/null | tail -n 1)"
  if [[ -n "$EXISTING_URL" ]]; then DB_PASSWORD="$EXISTING_URL"; fi
  sudo -u postgres psql -v ON_ERROR_STOP=1 -c "ALTER ROLE router_control LOGIN PASSWORD '$DB_PASSWORD'"
fi
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='router_control'" | grep -q 1 || \
  sudo -u postgres createdb -O router_control router_control

APP_URL="http://$DOMAIN"
[[ -n "$DOMAIN" ]] || APP_URL="http://$(hostname -I | awk '{print $1}')"
ADMIN_CREATED=false
if [[ ! -s "$APP_ROOT/shared/.env" ]]; then
  ADMIN_CREATED=true
  AUTH_SECRET="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
  ENCRYPTION_KEY="$(node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))')"
  SEED_ADMIN_PASSWORD="${SEED_ADMIN_PASSWORD:-$(node -e 'process.stdout.write(require("crypto").randomBytes(18).toString("base64url"))')}"
  (umask 077; cat > "$APP_ROOT/shared/.env" <<EOF
NODE_ENV=production
PORT=3005
HOSTNAME=127.0.0.1
NEXT_PUBLIC_APP_URL=$APP_URL
APP_URL=$APP_URL
DATABASE_URL=postgresql://router_control:$DB_PASSWORD@127.0.0.1:5432/router_control
AUTH_URL=$APP_URL
AUTH_SECRET=$AUTH_SECRET
ENCRYPTION_KEY=$ENCRYPTION_KEY
SEED_ADMIN_PASSWORD=$SEED_ADMIN_PASSWORD
GITHUB_REPO=$REPO
GITHUB_TOKEN=${GITHUB_TOKEN:-}
TRUSTED_PROXIES=127.0.0.1,::1
EOF
  )
fi
chown "$APP_USER:$APP_USER" "$APP_ROOT/shared/.env"
chmod 0600 "$APP_ROOT/shared/.env"

BOOTSTRAP_WORK="$APP_ROOT/staging/bootstrap-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p "$BOOTSTRAP_WORK"
FETCH_JSON="$(BOOTSTRAP_REPO="$REPO" BOOTSTRAP_WORK="$BOOTSTRAP_WORK" BOOTSTRAP_TAG="$RELEASE_TAG" BOOTSTRAP_HELPER="$SCRIPT_DIR/fetch-release-artifact.cjs" node <<'NODE'
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const { spawnSync } = require("child_process");

async function downloadAsset(asset, token, dest, maxBytes) {
  if (!String(asset.url || "").startsWith("https://api.github.com/repos/")) throw new Error("Недопустимый URL asset");
  const response = await fetch(asset.url, {
    headers: { Accept: "application/octet-stream", Authorization: `Bearer ${token}`, "User-Agent": "Router-Control-Bootstrap" },
    signal: AbortSignal.timeout(15 * 60 * 1000),
  });
  if (!response.ok || !response.body) throw new Error(`GitHub asset HTTP ${response.status}`);
  const fd = fs.openSync(dest, "w", 0o600);
  let total = 0;
  try {
    for await (const chunk of response.body) {
      total += chunk.length;
      if (total > maxBytes) throw new Error("Архив слишком большой");
      fs.writeSync(fd, chunk);
    }
  } finally {
    fs.closeSync(fd);
  }
  if (total === 0) throw new Error("Скачанный asset пуст");
}

function parseSha(text, assetName) {
  const m = /^([0-9a-fA-F]{64})[ \t]+\*?(\S.*)$/.exec(String(text).trim());
  if (!m) throw new Error("Неверный формат .sha256");
  if (assetName && m[2].trim() !== assetName) throw new Error("В .sha256 указано другое имя файла");
  return m[1].toLowerCase();
}

(async () => {
  const { BOOTSTRAP_REPO: repo, BOOTSTRAP_WORK: work, BOOTSTRAP_TAG: tag } = process.env;
  const maxBytes = 1024 * 1024 * 1024;
  let resolvedTag = tag || "";
  let archivePath = "";
  let expectedSha = "";

  if (process.env.DEPLOY_ARTIFACT_PATH) {
    const source = path.resolve(process.env.DEPLOY_ARTIFACT_PATH);
    const match = /router-control-(?:v)?(\d+\.\d+\.\d+)\.tar\.gz$/.exec(path.basename(source));
    if (!resolvedTag && match) resolvedTag = `v${match[1]}`;
    if (!/^v\d+\.\d+\.\d+$/.test(resolvedTag)) throw new Error("Задайте ROUTER_CONTROL_RELEASE_TAG=vX.Y.Z для офлайн-архива");
    const assetName = `router-control-${resolvedTag.slice(1)}.tar.gz`;
    if (path.basename(source) !== assetName) throw new Error(`Имя офлайн-архива должно быть ${assetName}`);
    if (process.env.DEPLOY_SHA256_FILE) {
      expectedSha = parseSha(fs.readFileSync(process.env.DEPLOY_SHA256_FILE, "utf8"), assetName);
    } else if (process.env.DEPLOY_EXPECTED_SHA256) {
      expectedSha = process.env.DEPLOY_EXPECTED_SHA256.trim().toLowerCase();
    } else throw new Error("Укажите DEPLOY_SHA256_FILE или DEPLOY_EXPECTED_SHA256");
    archivePath = path.join(work, assetName);
    fs.copyFileSync(source, archivePath);
  } else {
    const headers = { Accept: "application/vnd.github+json", "User-Agent": "Router-Control-Bootstrap" };
    if (process.env.GITHUB_TOKEN) headers.Authorization = `Bearer ${process.env.GITHUB_TOKEN}`;
    const endpoint = resolvedTag
      ? `https://api.github.com/repos/${repo}/releases/tags/${encodeURIComponent(resolvedTag)}`
      : `https://api.github.com/repos/${repo}/releases/latest`;
    const response = await fetch(endpoint, { headers, signal: AbortSignal.timeout(30000) });
    if (!response.ok) throw new Error(`GitHub Releases API вернул HTTP ${response.status}`);
    const release = await response.json();
    resolvedTag = release.tag_name;
    if (!/^v\d+\.\d+\.\d+$/.test(resolvedTag)) throw new Error("Поддерживаются только стабильные релизы vX.Y.Z");
    const assetName = `router-control-${resolvedTag.slice(1)}.tar.gz`;
    const archiveAsset = release.assets.find((a) => a.name === assetName);
    const shaAsset = release.assets.find((a) => a.name === `${assetName}.sha256`);
    if (!archiveAsset || !shaAsset) throw new Error(`В релизе нет ${assetName} или ${assetName}.sha256`);
    archivePath = path.join(work, assetName);
    const shaPath = path.join(work, `${assetName}.sha256`);
    await downloadAsset(shaAsset, process.env.GITHUB_TOKEN || "", shaPath, 16384);
    expectedSha = parseSha(fs.readFileSync(shaPath, "utf8"), assetName);
    await downloadAsset(archiveAsset, process.env.GITHUB_TOKEN || "", archivePath, maxBytes);
  }

  const version = resolvedTag.slice(1);
  const actualSha = crypto.createHash("sha256").update(fs.readFileSync(archivePath)).digest("hex");
  if (actualSha !== expectedSha) throw new Error("SHA256 release-архива не совпадает");

  if (process.env.BOOTSTRAP_HELPER && fs.existsSync(process.env.BOOTSTRAP_HELPER)) {
    const helper = require(process.env.BOOTSTRAP_HELPER);
    await helper.verifyTarArchive(archivePath);
  }
  const candidateDir = path.join(work, "candidate");
  fs.mkdirSync(candidateDir, { recursive: true });
  const tar = spawnSync("tar", ["-xzf", archivePath, "-C", candidateDir, "--no-same-owner"], { encoding: "utf8" });
  if (tar.status !== 0) throw new Error("Распаковка release-архива не удалась: " + tar.stderr);
  if (process.env.BOOTSTRAP_HELPER && fs.existsSync(process.env.BOOTSTRAP_HELPER)) {
    require(process.env.BOOTSTRAP_HELPER).assertExtractedRelease(candidateDir, version);
  }
  const pkg = JSON.parse(fs.readFileSync(path.join(candidateDir, "package.json"), "utf8"));
  if (pkg.version !== version || fs.existsSync(path.join(candidateDir, ".env"))) throw new Error("Содержимое архива не прошло проверку версии/.env");
  process.stdout.write(JSON.stringify({ candidateDir, version, tag: resolvedTag }));
})().catch((error) => { console.error(error.message || String(error)); process.exit(1); });
NODE
)"

CANDIDATE_DIR="$(node -p 'JSON.parse(process.argv[1]).candidateDir' "$FETCH_JSON")"
PKG_VERSION="$(node -p 'JSON.parse(process.argv[1]).version' "$FETCH_JSON")"

# Обновляем NEXT_PUBLIC_APP_VERSION в shared/.env без изменения прочих ключей.
node -e '
const fs = require("fs");
const [file, version] = process.argv.slice(1);
let text = fs.readFileSync(file, "utf8");
if (/^NEXT_PUBLIC_APP_VERSION=.*$/m.test(text)) text = text.replace(/^NEXT_PUBLIC_APP_VERSION=.*$/m, `NEXT_PUBLIC_APP_VERSION=${version}`);
else text += `\nNEXT_PUBLIC_APP_VERSION=${version}\n`;
fs.writeFileSync(file, text);
' "$APP_ROOT/shared/.env" "$PKG_VERSION"

ln -s "$APP_ROOT/shared/.env" "$CANDIDATE_DIR/.env"
ln -s "$APP_ROOT/shared/.env" "$CANDIDATE_DIR/migrate/.env"
(cd "$CANDIDATE_DIR/migrate" && node -e '
const fs = require("fs"), util = require("util"), { spawnSync } = require("child_process");
const env = { ...process.env, ...util.parseEnv(fs.readFileSync(".env", "utf8")), NODE_ENV: "production" };
const r = spawnSync(process.execPath, ["node_modules/prisma/build/index.js", "migrate", "deploy"], { cwd: process.cwd(), env, stdio: "inherit" });
process.exit(r.status ?? 1);
')

if (( ADMIN_CREATED == true )) || [[ "${FORCE_SEED:-0}" == "1" ]]; then
  (cd "$CANDIDATE_DIR/migrate" && node -e '
const fs = require("fs"), util = require("util"), { spawnSync } = require("child_process");
const env = { ...process.env, ...util.parseEnv(fs.readFileSync(".env", "utf8")), NODE_ENV: "production" };
const r = spawnSync(process.execPath, ["seed.cjs"], { cwd: process.cwd(), env, stdio: "inherit" });
process.exit(r.status ?? 1);
')
fi

RELEASE_DIR="$APP_ROOT/releases/$PKG_VERSION"
if [[ -e "$RELEASE_DIR" ]]; then
  RELEASE_DIR="$APP_ROOT/releases/$PKG_VERSION-bootstrap-$(date -u +%H%M%S)"
fi
chown -R --no-dereference root:root "$CANDIDATE_DIR"
find "$CANDIDATE_DIR" -type d -exec chmod 0755 {} +
find "$CANDIDATE_DIR" -type f ! -perm /111 -exec chmod 0644 {} +
find "$CANDIDATE_DIR" -type f -perm /111 -exec chmod 0755 {} +
rm -rf -- "$CANDIDATE_DIR/.next/cache"
mv "$CANDIDATE_DIR" "$RELEASE_DIR"
rmdir "$BOOTSTRAP_WORK" 2>/dev/null || rm -rf -- "$BOOTSTRAP_WORK"

TMP_CURRENT="$APP_ROOT/.current.bootstrap.$$"
REL_TARGET="releases/$(basename "$RELEASE_DIR")"
ln -s "$REL_TARGET" "$TMP_CURRENT"
mv -Tf "$TMP_CURRENT" "$APP_ROOT/current"

ROUTER_CONTROL_APP_ROOT="$APP_ROOT" \
ROUTER_CONTROL_USER="$APP_USER" \
ROUTER_CONTROL_GROUP="$APP_USER" \
ROUTER_CONTROL_NODE=/usr/local/bin/node \
  "$RELEASE_DIR/deploy/install-systemd.sh"

node "$APP_ROOT/runner/health-check.cjs" "$APP_ROOT/current" "$PKG_VERSION"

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
curl --fail --silent http://127.0.0.1:3005/api/health-check >/dev/null

echo
echo "============================================================"
echo "Router Control $PKG_VERSION установлен из release-архива и health-check пройден."
echo "Адрес: $APP_URL"
echo "Журнал установки: $LOG_FILE"
if [[ "$ADMIN_CREATED" == "true" ]]; then
  echo "Email администратора: admin@router-control.local"
  echo "Пароль администратора: $SEED_ADMIN_PASSWORD"
  echo "После входа измените почту и пароль в профиле."
else
  echo "Используйте существующую учётную запись администратора."
fi
echo "============================================================"
