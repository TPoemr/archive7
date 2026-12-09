#!/usr/bin/env python3
"""Local live-service integration test. Credentials below are integration-only."""

import datetime
import hashlib
import hmac
import html
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import urllib.parse
from html.parser import HTMLParser
from pathlib import Path

import requests

ROOT = Path(__file__).resolve().parents[1]
API = "http://127.0.0.1:18082"
OIDC_ISSUER = "http://127.0.0.1:18080"
S3_ENDPOINT = "http://127.0.0.1:19000"
KMS_ENDPOINT = "http://127.0.0.1:14566"
LDAP_HOST = "127.0.0.1"
LDAP_PORT = 1389
LDAP_ADMIN_PASSWORD = "integration-admin-password"
OIDC_PASSWORD = "integration-password"
S3_ACCESS = "S3RVER"
S3_SECRET = "S3RVER"
REGION = "us-east-1"
BUCKET = "archive7-integration"


def aws_request(method, url, service, payload=b"", extra_headers=None, access_key=None, secret_key=None):
    parsed = urllib.parse.urlsplit(url)
    access_key = access_key or S3_ACCESS
    secret_key = secret_key or S3_SECRET
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(payload).hexdigest()
    headers = {
        "host": parsed.netloc,
        "x-amz-date": amz_date,
        "x-amz-content-sha256": payload_hash,
    }
    headers.update(extra_headers or {})
    names = sorted(headers)
    canonical_headers = "".join(f"{name}:{headers[name].strip()}\n" for name in names)
    canonical_uri = urllib.parse.quote(parsed.path or "/", safe="/-_.~")
    canonical_query = "&".join(
        f"{urllib.parse.quote(k, safe='-_.~')}={urllib.parse.quote(v, safe='-_.~')}"
        for k, v in sorted(urllib.parse.parse_qsl(parsed.query, keep_blank_values=True))
    )
    canonical_request = "\n".join([
        method,
        canonical_uri,
        canonical_query,
        canonical_headers,
        ";".join(names),
        payload_hash,
    ])
    scope = f"{date_stamp}/{REGION}/{service}/aws4_request"
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256",
        amz_date,
        scope,
        hashlib.sha256(canonical_request.encode()).hexdigest(),
    ])

    def sign(key, value):
        return hmac.new(key, value.encode(), hashlib.sha256).digest()

    signing_key = sign(("AWS4" + secret_key).encode(), date_stamp)
    signing_key = sign(signing_key, REGION)
    signing_key = sign(signing_key, service)
    signing_key = sign(signing_key, "aws4_request")
    signature = hmac.new(signing_key, string_to_sign.encode(), hashlib.sha256).hexdigest()
    headers["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={';'.join(names)}, Signature={signature}"
    )
    return requests.request(method, url, headers=headers, data=payload, timeout=30)


def wait_http(url, timeout=180, verify=True):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            response = requests.get(url, timeout=3, verify=verify)
            if response.status_code < 500:
                return response
            last = response
        except requests.RequestException as error:
            last = error
        time.sleep(2)
    raise RuntimeError(f"Service not ready: {url}: {last}")


class LoginFormParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.action = None
        self.fields = {}

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "form" and self.action is None:
            self.action = attrs.get("action")
        if tag in ("input", "button") and attrs.get("name"):
            self.fields[attrs["name"]] = attrs.get("value", "")


def oidc_login(tenant_id, api=API, username="live-oidc-alice", password=OIDC_PASSWORD, verify=True):
    start = requests.get(
        f"{api}/v1/auth/oidc/start",
        params={"tenantId": tenant_id},
        timeout=15,
        verify=verify,
    )
    start.raise_for_status()
    authorization_uri = start.json()["authorizationUri"]
    session = requests.Session()
    session.verify = verify
    page = session.get(authorization_uri, timeout=20)
    page.raise_for_status()
    parser = LoginFormParser()
    parser.feed(page.text)
    if not parser.action:
        raise RuntimeError("OIDC provider login form was not found")
    form = dict(parser.fields)
    form.update({"username": username, "password": password})
    login = session.post(
        urllib.parse.urljoin(page.url, html.unescape(parser.action)),
        data=form,
        allow_redirects=False,
        timeout=20,
    )
    if login.status_code not in (302, 303):
        raise RuntimeError(f"OIDC provider login failed with HTTP {login.status_code}")
    callback = login.headers["location"]
    for _ in range(6):
        if callback.startswith(f"{api}/v1/auth/oidc/callback"):
            break
        interaction = session.get(
            urllib.parse.urljoin(login.url, callback),
            allow_redirects=False,
            timeout=20,
        )
        if interaction.status_code == 200:
            interaction_parser = LoginFormParser()
            interaction_parser.feed(interaction.text)
            if not interaction_parser.action:
                raise RuntimeError("OIDC consent form was not found")
            interaction = session.post(
                urllib.parse.urljoin(interaction.url, html.unescape(interaction_parser.action)),
                allow_redirects=False,
                timeout=20,
            )
        callback = interaction.headers.get("location")
        if not callback:
            raise RuntimeError("OIDC interaction did not continue")
    callback_query = urllib.parse.parse_qs(urllib.parse.urlsplit(callback).query)
    if "code" not in callback_query or "state" not in callback_query:
        raise RuntimeError("OIDC provider callback did not contain code and state")
    callback_url = f"{api}/v1/auth/oidc/callback?{urllib.parse.urlsplit(callback).query}&tenantId={tenant_id}"
    completed = requests.get(callback_url, allow_redirects=False, timeout=20, verify=verify)
    if completed.status_code not in (302, 303):
        raise RuntimeError(f"OIDC callback failed with HTTP {completed.status_code}: {completed.text[:500]}")
    location = completed.headers["location"]
    fragment = urllib.parse.urlsplit(location).fragment
    tokens = urllib.parse.parse_qs(fragment)
    if "accessToken" not in tokens or "refreshToken" not in tokens:
        raise RuntimeError(f"Desktop callback did not contain tokens: {location}")
    return tokens["accessToken"][0], tokens["refreshToken"][0]


def api_request(method, path, token=None, api=API, **kwargs):
    headers = kwargs.pop("headers", {})
    if token:
        headers["authorization"] = f"Bearer {token}"
    response = requests.request(method, f"{api}{path}", headers=headers, timeout=60, **kwargs)
    if response.status_code >= 400:
        raise RuntimeError(f"API {method} {path} failed: {response.status_code} {response.text[:300]}")
    return response


def main():
    wait_http(f"{OIDC_ISSUER}/.well-known/openid-configuration")
    wait_http(f"{S3_ENDPOINT}/")
    wait_http(f"{KMS_ENDPOINT}/")

    bucket_response = aws_request("PUT", f"{S3_ENDPOINT}/{BUCKET}", "s3")
    if bucket_response.status_code not in (200, 409):
        raise RuntimeError(f"S3 bucket creation failed: {bucket_response.status_code} {bucket_response.text[:300]}")

    kms_payload = json.dumps({"Description": "ARCHIVE 7 live integration", "KeySpec": "SYMMETRIC_DEFAULT", "KeyUsage": "ENCRYPT_DECRYPT"}).encode()
    kms_response = aws_request(
        "POST",
        f"{KMS_ENDPOINT}/",
        "kms",
        kms_payload,
        {"content-type": "application/x-amz-json-1.1", "x-amz-target": "TrentService.CreateKey"},
    )
    kms_response.raise_for_status()
    key_id = kms_response.json()["KeyMetadata"]["KeyId"]

    generate_payload = json.dumps({"KeyId": key_id, "KeySpec": "AES_256"}).encode()
    generated = aws_request(
        "POST", f"{KMS_ENDPOINT}/", "kms", generate_payload,
        {"content-type": "application/x-amz-json-1.1", "x-amz-target": "TrentService.GenerateDataKey"},
    )
    generated.raise_for_status()
    generated_json = generated.json()
    decrypt_payload = json.dumps({"CiphertextBlob": generated_json["CiphertextBlob"]}).encode()
    decrypted = aws_request(
        "POST", f"{KMS_ENDPOINT}/", "kms", decrypt_payload,
        {"content-type": "application/x-amz-json-1.1", "x-amz-target": "TrentService.Decrypt"},
    )
    decrypted.raise_for_status()
    if decrypted.json()["Plaintext"] != generated_json["Plaintext"]:
        raise RuntimeError("KMS GenerateDataKey/Decrypt round-trip failed")

    database_name = f"archive7_live_{os.getpid()}_{int(time.time())}"
    subprocess.run(["docker", "exec", "archive7-platform-postgres", "createdb", "-U", "archive7", database_name], check=True)
    oidc_subject = "live-oidc-alice"
    ldap_subject = "uid=ldap-alice,ou=people,dc=example,dc=com"
    members = [
        {"issuer": OIDC_ISSUER, "subject": oidc_subject, "displayName": "Alice OIDC", "email": "alice@example.com", "role": "admin"},
        {"issuer": f"ldap:{LDAP_HOST}:{LDAP_PORT}", "subject": ldap_subject, "displayName": "Alice LDAP", "email": "ldap-alice@example.com", "role": "reader"},
    ]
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
        "A7_TOKEN_SECRET": "live-integration-token-secret-at-least-32-bytes",
        "A7_LISTEN_HOST": "127.0.0.1",
        "A7_LISTEN_PORT": "18082",
        "A7_OIDC_ISSUER": OIDC_ISSUER,
        "A7_OIDC_CLIENT_ID": "archive7-desktop",
        "A7_OIDC_CLIENT_SECRET": "integration-client-secret",
        "A7_OIDC_REDIRECT_URI": f"{API}/v1/auth/oidc/callback",
        "A7_LDAP_HOST": LDAP_HOST,
        "A7_LDAP_PORT": str(LDAP_PORT),
        "A7_LDAP_TLS": "false",
        "A7_LDAP_BASE_DN": "ou=people,dc=example,dc=com",
        "A7_LDAP_BIND_DN_TEMPLATE": "uid={uid},ou=people,dc=example,dc=com",
        "A7_S3_ENDPOINT": S3_ENDPOINT,
        "A7_S3_BUCKET": BUCKET,
        "A7_S3_REGION": REGION,
        "A7_S3_ACCESS_KEY": S3_ACCESS,
        "A7_S3_SECRET_KEY": S3_SECRET,
        "A7_KMS_ENDPOINT": KMS_ENDPOINT,
        "A7_KMS_REGION": REGION,
        "A7_KMS_ACCESS_KEY": S3_ACCESS,
        "A7_KMS_SECRET_KEY": S3_SECRET,
        "A7_KMS_DATA_KEY_ID": key_id,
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

        oidc_access, oidc_refresh = oidc_login(tenant["tenantId"])
        me = api_request("GET", "/v1/me", oidc_access).json()
        if me["roles"] != ["admin"]:
            raise RuntimeError(f"Unexpected OIDC roles: {me['roles']}")

        ldap_login = requests.post(
            f"{API}/v1/auth/ldap",
            json={"tenantId": tenant["tenantId"], "username": "ldap-alice", "password": "integration-password"},
            timeout=30,
        )
        ldap_login.raise_for_status()
        ldap_tokens = ldap_login.json()
        ldap_me = api_request("GET", "/v1/me", ldap_tokens["accessToken"]).json()
        if ldap_me["roles"] != ["reader"]:
            raise RuntimeError(f"Unexpected LDAP roles: {ldap_me['roles']}")

        created = api_request(
            "POST", "/v1/archives", oidc_access,
            json={"repositoryId": tenant["repositoryId"], "accessionId": "live-accession", "archiveNumber": "LIVE-001", "title": "Live services contract", "accessLevel": "confidential"},
        ).json()
        payload = bytes((i * 37) % 256 for i in range(1024 * 1024))
        uploaded = api_request(
            "POST", f"/v1/archives/{created['id']}/objects?name=live.bin&mime=application/octet-stream",
            oidc_access, data=payload, headers={"content-type": "application/octet-stream"},
        ).json()
        downloaded = api_request("GET", f"/v1/objects/{uploaded['id']}", oidc_access).content
        if hashlib.sha256(downloaded).hexdigest() != uploaded["sha256"]:
            raise RuntimeError("S3 object download hash mismatch")

        forbidden = requests.get(f"{API}/v1/objects/{uploaded['id']}", headers={"authorization": f"Bearer {ldap_tokens['accessToken']}"}, timeout=30)
        if forbidden.status_code != 404:
            raise RuntimeError(f"LDAP reader unexpectedly accessed admin object: {forbidden.status_code}")

        listing = aws_request("GET", f"{S3_ENDPOINT}/{BUCKET}?list-type=2&prefix=tenants/{tenant['tenantId']}/", "s3")
        listing.raise_for_status()
        if b"<Key>" not in listing.content:
            raise RuntimeError("S3 listing did not contain the uploaded object")

        refreshed = requests.post(f"{API}/v1/auth/refresh", json={"tenantId": tenant["tenantId"], "refreshToken": oidc_refresh}, timeout=30)
        refreshed.raise_for_status()
        report = {
            "status": "passed",
            "oidc": {"issuer": OIDC_ISSUER, "user": "live-oidc-alice", "roles": me["roles"], "refreshRotated": refreshed.json()["refreshToken"] != oidc_refresh},
            "ldap": {"host": f"ldap://{LDAP_HOST}:{LDAP_PORT}", "user": "ldap-alice", "roles": ldap_me["roles"]},
            "s3": {"endpoint": S3_ENDPOINT, "bucket": BUCKET, "objectsListed": listing.content.count(b"<Key>")},
            "kms": {"endpoint": KMS_ENDPOINT, "generateDecryptRoundTrip": True, "serverEnvelopeUpload": True},
            "objectBytesVerified": len(downloaded),
            "measuredAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        }
        print(json.dumps(report, indent=2))
    except Exception:
        server_log.flush()
        server_log.seek(0)
        sys.stderr.write(server_log.read()[-4000:])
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
