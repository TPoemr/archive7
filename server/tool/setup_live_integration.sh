#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export PATH="$HOME/sdk/flutter/bin:$PATH"
mkdir -p .runtime/live-idp
if [[ ! -d .runtime/live-idp/node_modules/oidc-provider || ! -d .runtime/live-idp/node_modules/s3rver ]]; then
  npm install --prefix .runtime/live-idp oidc-provider@8.6.0 ldapjs@3.0.7 s3rver@3.7.1
fi
idp_pid=''
cleanup() {
  [[ -n "$idp_pid" ]] && kill "$idp_pid" 2>/dev/null || true
  [[ -n "$idp_pid" ]] && wait "$idp_pid" 2>/dev/null || true
}
trap cleanup EXIT
node tool/live_idp_server.js >.runtime/live-idp.log 2>&1 &
idp_pid=$!
python3 - <<'PY'
import socket, time, urllib.error, urllib.request

def ready(url):
    try:
        urllib.request.urlopen(url, timeout=2).read()
    except urllib.error.HTTPError as error:
        if error.code >= 500:
            raise

for _ in range(120):
    try:
        ready('http://127.0.0.1:18080/.well-known/openid-configuration')
        ready('http://127.0.0.1:19000/')
        ready('http://127.0.0.1:14566/')
        with socket.create_connection(('127.0.0.1', 1389), timeout=2):
            pass
        break
    except Exception:
        time.sleep(1)
else:
    raise SystemExit('Live OIDC/LDAP/S3/KMS services did not become ready')
PY
python3 tool/live_integration.py
