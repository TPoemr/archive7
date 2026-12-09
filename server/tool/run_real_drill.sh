#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export PATH="$HOME/sdk/flutter/bin:$PATH"
object_bytes="${2:-1073741824}"
required_bytes=$((object_bytes * 2 + 1073741824))
available_bytes="$(df --output=avail -B1 "$root" | tail -n 1 | tr -d ' ')"
if (( available_bytes < required_bytes )); then
  printf 'Insufficient disk space: need about %d GiB, available %d GiB\n' \
    "$(((required_bytes + 1073741823) / 1073741824))" \
    "$(((available_bytes + 1073741823) / 1073741824))" >&2
  exit 1
fi
export A7_S3_ENDPOINT=http://127.0.0.1:19000
export A7_S3_BUCKET=archive7-real
export A7_S3_REGION=us-east-1
export A7_S3_ACCESS_KEY=S3RVER
export A7_S3_SECRET_KEY=S3RVER
export A7_VAULT_ADDR=http://127.0.0.1:18200
export A7_VAULT_TOKEN="$(<.runtime/services/vault/token)"
export A7_VAULT_KMS_MOUNT=transit
export A7_KMS_DATA_KEY_ID=archive7-platform-data-key
export A7_KMS_BACKUP_KEY_ID=archive7-platform-backup-key
dart run tool/backup_restore_drill.dart --objects "${1:-100000}" --object-bytes "$object_bytes"
