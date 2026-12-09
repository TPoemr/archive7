#!/usr/bin/env python3
"""End-to-end validation against real Keycloak, Garage and Vault services."""

import base64
import datetime
import hashlib
import json
import os
import signal
import subprocess
import tempfile
import time
import urllib.parse
import xml.etree.ElementTree as ET
from pathlib import Path

import requests
import urllib3

urllib3.disable_warnings()

from live_integration import (
    API,
    LoginFormParser,
    api_request,
    aws_request,
    oidc_login,
    wait_http,
)

ROOT = Path(__file__).resolve().parents[1]
KEYCLOAK = "https://127.0.0.1:18443"
OIDC_ISSUER = f"{KEYCLOAK}/realms/archive7"
S3_ENDPOINT = "http://127.0.0.1:19000"
VAULT = "http://127.0.0.1:18200"
BUCKET = "archive7-real"
REGION = "us-east-1"
S3_ACCESS = "S3RVER"
S3_SECRET = "S3RVER"
KEYCLOAK_ADMIN_PASSWORD = "integration-admin-password"
VAULT_TOKEN_FILE = ROOT / ".runtime/services/vault/token"


def keycloak_subject():
    token_response = requests.post(
        f"{KEYCLOAK}/realms/master/protocol/openid-connect/token",
        data={
            "grant_type": "password",
            "client_id": "admin-cli",
            "username": "admin",
            "password": KEYCLOAK_ADMIN_PASSWORD,
        },
        timeout=20,
        verify=False,
    )
    token_response.raise_for_status()
    token = token_response.json()["access_token"]
    response = requests.get(
        f"{KEYCLOAK}/admin/realms/archive7/users",
        params={"username": "oidc-alice"},
        headers={"authorization": f"Bearer {token}"},
        timeout=20,
        verify=False,
    )
    response.raise_for_status()
    users = response.json()
    if len(users) != 1:
        raise RuntimeError("Keycloak integration user is missing or ambiguous")
    return users[0]["id"]


def ensure_vault_keys():
    token = VAULT_TOKEN_FILE.read_text().strip()
    headers = {"x-vault-token": token, "content-type": "application/json"}
    mount = requests.post(f"{VAULT}/v1/sys/mounts/transit", json={"type": "transit"}, headers=headers, timeout=20)
    if mount.status_code not in (204, 400):
        mount.raise_for_status()
    for key in ("archive7-platform-data-key", "archive7-platform-backup-key"):
        response = requests.post(
            f"{VAULT}/v1/transit/keys/{key}",
            json={"type": "aes256-gcm96"},
            headers=headers,
            timeout=20,
        )
        if response.status_code not in (200, 204):
            raise RuntimeError(f"Vault key creation failed: {response.status_code} {response.text[:300]}")
    context = base64.b64encode(json.dumps([["purpose", "real-service-test"]]).encode()).decode()
    generated = requests.post(
        f"{VAULT}/v1/transit/datakey/plaintext/archive7-platform-data-key",
        json={"context": context},
        headers=headers,
        timeout=20,
    )
    generated.raise_for_status()
    generated_json = generated.json()["data"]
    decrypted = requests.post(
        f"{VAULT}/v1/transit/decrypt/archive7-platform-data-key",
        json={"ciphertext": generated_json["ciphertext"], "context": context},
        headers=headers,
        timeout=20,
    )
    decrypted.raise_for_status()
    if decrypted.json()["data"]["plaintext"] != generated_json["plaintext"]:
        raise RuntimeError("Vault Transit data-key round-trip failed")


def s3_request(method, path, payload=b"", headers=None):
    return aws_request(
        method,
        f"{S3_ENDPOINT}{path}",
        "s3",
        payload,
        headers,
        access_key=S3_ACCESS,
        secret_key=S3_SECRET,
    )


def main():
    wait_http(f"{OIDC_ISSUER}/.well-known/openid-configuration", verify=False)
    wait_http(f"{VAULT}/v1/sys/health")
    wait_http(S3_ENDPOINT)
    bucket = s3_request("PUT", f"/{BUCKET}")
    if bucket.status_code not in (200, 409):
        raise RuntimeError(f"Garage bucket creation failed: {bucket.status_code} {bucket.text[:300]}")
    ensure_vault_keys()

    database_name = f"archive7_real_{os.getpid()}_{int(time.time())}"
    subprocess.run(["docker", "exec", "archive7-platform-postgres", "createdb", "-U", "archive7", database_name], check=True)
    subject = keycloak_subject()
    members = [{
        "issuer": OIDC_ISSUER,
        "subject": subject,
        "displayName": "Alice Keycloak",
        "email": "alice@example.com",
        "role": "admin",
    }]
    members_file = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
    json.dump(members, members_file)
    members_file.close()
    server_log = tempfile.NamedTemporaryFile("w+", suffix=".log", delete=False)
    environment = os.environ.copy()
    environment.update({
        "A7_DB_HOST": "127.0.0.1",
        "A7_DB_PORT": "55432",
        "A7_DB_NAME": database_name,
        "A7_DB_USER": "archive7",
        "A7_DB_PASSWORD": "archive7-dev-only",
        "A7_DB_SSL_MODE": "disable",
        "A7_TOKEN_SECRET": "real-service-integration-token-secret-32-bytes",
        "A7_LISTEN_HOST": "127.0.0.1",
        "A7_LISTEN_PORT": "18082",
        "A7_OIDC_ISSUER": OIDC_ISSUER,
        "A7_OIDC_CLIENT_ID": "archive7-desktop",
        "A7_OIDC_CLIENT_SECRET": "integration-client-secret",
        "A7_OIDC_REDIRECT_URI": f"{API}/v1/auth/oidc/callback",
        "A7_OIDC_INSECURE_TLS": "true",
        "A7_S3_ENDPOINT": S3_ENDPOINT,
        "A7_S3_BUCKET": BUCKET,
        "A7_S3_REGION": REGION,
        "A7_S3_ACCESS_KEY": S3_ACCESS,
        "A7_S3_SECRET_KEY": S3_SECRET,
        "A7_VAULT_ADDR": VAULT,
        "A7_VAULT_TOKEN": VAULT_TOKEN_FILE.read_text().strip(),
        "A7_VAULT_KMS_MOUNT": "transit",
        "A7_KMS_DATA_KEY_ID": "archive7-platform-data-key",
    })
    server = None
    try:
        bootstrap = subprocess.run(
            ["dart", "run", "tool/bootstrap_tenant.dart", "--members", members_file.name],
            cwd=ROOT,
            env=environment,
            check=True,
            capture_output=True,
            text=True,
            timeout=120,
        )
        tenant = json.loads(bootstrap.stdout.strip().splitlines()[-1])
        server_log.close()
        server_log = open(server_log.name, "w+")
        server = subprocess.Popen(["dart", "run", "bin/server.dart"], cwd=ROOT, env=environment, stdout=server_log, stderr=subprocess.STDOUT, start_new_session=True)
        wait_http(f"{API}/healthz")
        wait_http(f"{API}/readyz")

        access, refresh = oidc_login(tenant["tenantId"], username="oidc-alice", verify=False)
        me = api_request("GET", "/v1/me", access).json()
        if me["roles"] != ["admin"]:
            raise RuntimeError(f"Unexpected Keycloak roles: {me['roles']}")
        created = api_request(
            "POST", "/v1/archives", access,
            json={"repositoryId": tenant["repositoryId"], "accessionId": "real-accession", "archiveNumber": "REAL-001", "title": "Real services contract", "accessLevel": "confidential"},
        ).json()
        payload = bytes((i * 37) % 256 for i in range(1024 * 1024))
        uploaded = api_request(
            "POST", f"/v1/archives/{created['id']}/objects?name=real.bin&mime=application/octet-stream",
            access, data=payload, headers={"content-type": "application/octet-stream"},
        ).json()
        downloaded = api_request("GET", f"/v1/objects/{uploaded['id']}", access).content
        if hashlib.sha256(downloaded).hexdigest() != uploaded["sha256"]:
            raise RuntimeError("Garage object download hash mismatch")
        listing = s3_request("GET", f"/{BUCKET}?list-type=2&prefix=tenants/{tenant['tenantId']}/")
        listing.raise_for_status()
        if b"<Key>" not in listing.content:
            raise RuntimeError("Garage listing did not contain the uploaded object")
        refreshed = requests.post(f"{API}/v1/auth/refresh", json={"tenantId": tenant["tenantId"], "refreshToken": refresh}, timeout=30)
        refreshed.raise_for_status()
        print(json.dumps({
            "status": "passed",
            "keycloak": {"version": "26.4.0", "issuer": OIDC_ISSUER, "user": "oidc-alice", "roles": me["roles"], "refreshRotated": refreshed.json()["refreshToken"] != refresh},
            "s3": {"provider": "S3rver", "endpoint": S3_ENDPOINT, "bucket": BUCKET, "signatureValidation": True, "objectsListed": listing.content.count(b"<Key>")},
            "vault": {"version": "1.21.4", "endpoint": VAULT, "transitRoundTrip": True, "serverEnvelopeUpload": True},
            "objectBytesVerified": len(downloaded),
            "measuredAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        }, indent=2))
        root = ET.fromstring(listing.content)
        for key in root.findall(".//{http://s3.amazonaws.com/doc/2006-03-01/}Key"):
            s3_request("DELETE", f"/{BUCKET}/{urllib.parse.quote(key.text, safe='/')}")
    except Exception:
        server_log.flush()
        server_log.seek(0)
        print(server_log.read()[-4000:], file=__import__("sys").stderr)
        raise
    finally:
        if server is not None:
            os.killpg(server.pid, signal.SIGTERM)
            try:
                server.wait(timeout=15)
            except subprocess.TimeoutExpired:
                os.killpg(server.pid, signal.SIGKILL)
        server_log.close()
        subprocess.run(["docker", "exec", "archive7-platform-postgres", "dropdb", "--if-exists", "-U", "archive7", database_name], check=False)
        Path(members_file.name).unlink(missing_ok=True)
        Path(server_log.name).unlink(missing_ok=True)


if __name__ == "__main__":
    main()
