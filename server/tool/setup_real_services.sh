#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
services="$root/.runtime/services"
mkdir -p "$services/keycloak" "$services/vault" "$services/real-services"

fetch_verified() {
  local name="$1" url="$2" expected="$3" destination="$4"
  if [[ -f "$destination" ]]; then
    printf '%s  %s\n' "$expected" "$destination" | sha256sum -c - >/dev/null
    return
  fi
  curl -L --fail --retry 3 -o "$destination" "$url"
  printf '%s  %s\n' "$expected" "$destination" | sha256sum -c -
}

if [[ ! -x "$services/keycloak/bin/kc.sh" ]]; then
  fetch_verified keycloak \
    'https://repo1.maven.org/maven2/org/keycloak/keycloak-quarkus-dist/26.4.0/keycloak-quarkus-dist-26.4.0.tar.gz' \
    '9fe5f9213ecf83f24b53b27409f3e0f20e10edce36aaa0828778a57c80f07a87889b681990fe221b884b7932fa9c9dd0ee9811b9349554f1aa287ab63c9f3dae' \
    "$services/keycloak.tar.gz"
  tar -xzf "$services/keycloak.tar.gz" -C "$services/keycloak" --strip-components=1
  rm "$services/keycloak.tar.gz"
fi

if [[ ! -x "$services/vault/vault" ]]; then
  fetch_verified vault \
    'https://releases.hashicorp.com/vault/1.21.4/vault_1.21.4_linux_amd64.zip' \
    '889b681990fe221b884b7932fa9c9dd0ee9811b9349554f1aa287ab63c9f3dae' \
    "$services/vault.zip"
  bsdtar -xf "$services/vault.zip" -C "$services/vault"
  rm "$services/vault.zip"
fi

if [[ ! -d "$services/real-services/node_modules/s3rver" ]]; then
  npm install --prefix "$services/real-services" s3rver@3.7.1
fi

if [[ ! -f "$services/keycloak/local.crt" ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$services/keycloak/local.key" \
    -out "$services/keycloak/local.crt" \
    -days 30 -subj '/CN=127.0.0.1' \
    -addext 'subjectAltName=IP:127.0.0.1,DNS:localhost' >/dev/null 2>&1
  chmod 600 "$services/keycloak/local.key"
fi
mkdir -p "$services/keycloak/data/import"
cp deploy/integration/keycloak-realm.json "$services/keycloak/data/import/archive7-realm.json"

port_open() {
  python3 - "$1" <<'PY'
import socket,sys
s=socket.socket();s.settimeout(0.2)
try:
 s.connect(('127.0.0.1',int(sys.argv[1])));sys.exit(0)
except OSError:
 sys.exit(1)
finally:
 s.close()
PY
}

if ! port_open 18443; then
  setsid env JAVA_HOME=$HOME/.local/opt/ohos-cli/command-line-tools/tool/jre \
    PATH="$HOME/.local/opt/ohos-cli/command-line-tools/tool/jre/bin:$PATH" \
    KC_HEALTH_ENABLED=true KC_BOOTSTRAP_ADMIN_USERNAME=admin \
    "KC_BOOTSTRAP_ADMIN_PASSWORD=${KC_BOOTSTRAP_ADMIN_PASSWORD:?set KC_BOOTSTRAP_ADMIN_PASSWORD}" \
    "$services/keycloak/bin/kc.sh" start-dev --import-realm \
    --hostname=https://127.0.0.1:18443 --http-enabled=true \
    --http-host=127.0.0.1 --http-port=18080 \
    --https-certificate-file="$services/keycloak/local.crt" \
    --https-certificate-key-file="$services/keycloak/local.key" \
    --https-port=18443 --health-enabled=true \
    >"$services/keycloak.log" 2>&1 < /dev/null &
  echo $! > "$services/keycloak.pid"
fi

cat > "$services/vault/vault.hcl" <<EOF
storage "file" {
  path = "$services/vault/data"
}
listener "tcp" {
  address     = "127.0.0.1:18200"
  tls_disable = 1
}
api_addr      = "http://127.0.0.1:18200"
ui            = false
disable_mlock = true
EOF

if ! port_open 18200; then
  setsid "$services/vault/vault" server -config="$services/vault/vault.hcl" \
    >"$services/vault.log" 2>&1 < /dev/null &
  echo $! > "$services/vault.pid"
fi

for _ in $(seq 1 120); do
  if curl -ksS https://127.0.0.1:18443/realms/archive7/.well-known/openid-configuration >/dev/null 2>&1 \
    && curl -sS http://127.0.0.1:18200/v1/sys/health >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

export VAULT_ADDR=http://127.0.0.1:18200
if [[ ! -f "$services/vault/token" ]]; then
  "$services/vault/vault" operator init -key-shares=1 -key-threshold=1 -format=json \
    > "$services/vault/init.json"
  chmod 600 "$services/vault/init.json"
  unseal_key="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["unseal_keys_b64"][0])' "$services/vault/init.json")"
  "$services/vault/vault" operator unseal "$unseal_key" >/dev/null
  python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["root_token"])' "$services/vault/init.json" \
    > "$services/vault/token"
  chmod 600 "$services/vault/token"
fi
root_token="$(<"$services/vault/token")"
VAULT_TOKEN="$root_token" "$services/vault/vault" secrets enable -path=transit transit >/dev/null 2>&1 || true
for key in archive7-platform-data-key archive7-platform-backup-key; do
  VAULT_TOKEN="$root_token" "$services/vault/vault" write -f "transit/keys/$key" \
    type=aes256-gcm96 >/dev/null
done

if ! port_open 19000; then
  setsid node tool/real_s3_server.js >"$services/s3rver.log" 2>&1 < /dev/null &
  echo $! > "$services/s3rver.pid"
fi

for _ in $(seq 1 60); do
  if curl -sS http://127.0.0.1:19000/ >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
printf 'Keycloak: https://127.0.0.1:18443/realms/archive7\nS3rver: http://127.0.0.1:19000\nVault: http://127.0.0.1:18200\n'
