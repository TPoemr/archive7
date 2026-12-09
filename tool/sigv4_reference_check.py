"""S3 SigV4 预签名校验（AWS 官方 botocore 基准）。

与 tool/sigv4_reference_check.dart（本项目 S3Storage 实现）比对签名：
两者输出的 SIGNATURE 应完全一致。

依赖：pip install botocore
用法：python tool/sigv4_reference_check.py
"""

from datetime import datetime, timezone

import botocore.auth as bauth
from botocore.auth import SigV4QueryAuth
from botocore.awsrequest import AWSRequest
from botocore.credentials import Credentials

# 固定时间，保证与 Dart 侧 now: () => DateTime.utc(2026, 11, 21, 6, 0, 0) 对齐。
FIXED_NOW = datetime(2026, 11, 21, 6, 0, 0, tzinfo=timezone.utc)
bauth.get_current_datetime = lambda: FIXED_NOW

request = AWSRequest(
    method="GET",
    url="http://192.168.1.10:9000/backups/archive7/a.7z",
)
signer = SigV4QueryAuth(
    Credentials("AKIDEXAMPLE", "SECRET"),
    "s3",
    "us-east-1",
    expires=3600,
)
# 与 S3Storage 对齐：预签名 payload hash 使用 UNSIGNED-PAYLOAD，
# 而不是 botocore 默认的空串 SHA256。
signer.payload = lambda req: "UNSIGNED-PAYLOAD"

request.context["timestamp"] = "20261121T060000Z"
signer._modify_request_before_signing(request)
canonical = signer.canonical_request(request)
sts = signer.string_to_sign(request, canonical)
signature = signer.signature(sts, request)

print("X-Amz-Date=20261121T060000Z")
print("payload=" + signer.payload(request))
print("SIGNATURE=" + signature)
