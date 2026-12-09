#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export PATH="$HOME/sdk/flutter/bin:$PATH"
object_bytes="${2:-1073741824}"
if [[ ! "$object_bytes" =~ ^[0-9]+$ ]] || (( object_bytes < 1 )); then
  echo 'object-bytes must be a positive integer' >&2
  exit 1
fi
required_bytes=$((object_bytes * 2 + 1073741824))
available_bytes="$(df --output=avail -B1 "$root" | tail -n 1 | tr -d ' ')"
if (( available_bytes < required_bytes )); then
  printf 'Insufficient disk space: need about %d GiB, available %d GiB\n' \
    "$(((required_bytes + 1073741823) / 1073741824))" \
    "$(((available_bytes + 1073741823) / 1073741824))" >&2
  exit 1
fi
mkdir -p .runtime/live-idp
if [[ ! -d .runtime/live-idp/node_modules/s3rver ]]; then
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
        ready('http://127.0.0.1:19000/')
        ready('http://127.0.0.1:14566/')
        break
    except Exception:
        time.sleep(1)
else:
    raise SystemExit('Live S3/KMS services did not become ready')
PY
key_id="$(python3 tool/prepare_live_services.py)"
export A7_S3_ENDPOINT=http://127.0.0.1:19000
export A7_S3_BUCKET=archive7-integration
export A7_S3_REGION=us-east-1
export A7_S3_ACCESS_KEY=S3RVER
export A7_S3_SECRET_KEY=S3RVER
export A7_KMS_ENDPOINT=http://127.0.0.1:14566
export A7_KMS_REGION=us-east-1
export A7_KMS_ACCESS_KEY=S3RVER
export A7_KMS_SECRET_KEY=S3RVER
export A7_KMS_DATA_KEY_ID="$key_id"
dart run tool/backup_restore_drill.dart --objects "${1:-100000}" --object-bytes "$object_bytes"
