#!/usr/bin/env python3
import json

from live_integration import (
    BUCKET,
    KMS_ENDPOINT,
    S3_ENDPOINT,
    aws_request,
)


def main():
    bucket = aws_request("PUT", f"{S3_ENDPOINT}/{BUCKET}", "s3")
    if bucket.status_code not in (200, 409):
        raise RuntimeError(f"S3 bucket creation failed: {bucket.status_code} {bucket.text[:300]}")
    payload = json.dumps({
        "Description": "ARCHIVE 7 production-scale drill",
        "KeySpec": "SYMMETRIC_DEFAULT",
        "KeyUsage": "ENCRYPT_DECRYPT",
    }).encode()
    response = aws_request(
        "POST",
        f"{KMS_ENDPOINT}/",
        "kms",
        payload,
        {"content-type": "application/x-amz-json-1.1", "x-amz-target": "TrentService.CreateKey"},
    )
    response.raise_for_status()
    print(response.json()["KeyMetadata"]["KeyId"])


if __name__ == "__main__":
    main()
