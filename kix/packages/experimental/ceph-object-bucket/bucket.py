"""Make one bucket on a Ceph object store match this instance's options.

Runs through the S3 API with the application's own key, so the bucket belongs
to that key's user. Reads the state before each change, so a second run
changes nothing:

1. Wait until the gateway answers.
2. Create the bucket when it does not exist. A bucket that another user owns
   fails the Job.
3. Replace the bucket's lifecycle rules with the ones asked for, or remove
   them when none are asked for.
"""

import base64
import datetime
import hashlib
import hmac
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

URL = os.environ["S3_URL"].rstrip("/")
REGION = os.environ["S3_REGION"]
BUCKET = os.environ["BUCKET"]
ACCESS_KEY = os.environ["ACCESS_KEY_ID"]
SECRET_KEY = os.environ["SECRET_ACCESS_KEY"]
# {"expireAfterDays": int or null, "abortIncompleteUploadsAfterDays": int or null}
LIFECYCLE = json.loads(os.environ["LIFECYCLE"])


def fail(message):
    print(f"ceph-object-bucket: {message}", file=sys.stderr)
    sys.exit(1)


def host_header():
    """Return the Host header as S3 clients write it, without a default port."""
    parts = urllib.parse.urlsplit(URL)
    default = {"http": 80, "https": 443}[parts.scheme]
    if parts.port in (None, default):
        return parts.hostname
    return f"{parts.hostname}:{parts.port}"


def sign(key, text):
    return hmac.new(key, text.encode(), hashlib.sha256).digest()


def signed_headers(method, path, query, body, now):
    """Return the headers of an AWS Signature Version 4 request."""
    stamp = now.strftime("%Y%m%dT%H%M%SZ")
    day = now.strftime("%Y%m%d")
    payload = hashlib.sha256(body).hexdigest()
    headers = {
        "host": host_header(),
        "x-amz-content-sha256": payload,
        "x-amz-date": stamp,
    }
    if body:
        # Ceph answers 403 when a request has a content type and does not sign
        # it, and urllib adds one to every request with a body.
        headers["content-type"] = "application/xml"
        headers["content-md5"] = base64.b64encode(hashlib.md5(body).digest()).decode()
    names = ";".join(sorted(headers))
    canonical = "\n".join(
        [method, path, query]
        + [f"{name}:{headers[name]}" for name in sorted(headers)]
        + ["", names, payload]
    )
    credential_scope = f"{day}/{REGION}/s3/aws4_request"
    to_sign = "\n".join(
        [
            "AWS4-HMAC-SHA256",
            stamp,
            credential_scope,
            hashlib.sha256(canonical.encode()).hexdigest(),
        ]
    )
    key = f"AWS4{SECRET_KEY}".encode()
    for part in (day, REGION, "s3", "aws4_request"):
        key = sign(key, part)
    signature = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    headers["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={ACCESS_KEY}/{credential_scope}, "
        f"SignedHeaders={names}, Signature={signature}"
    )
    return headers


def call(method, subresource="", body=b""):
    """Send one request for the bucket and return its HTTP status and body."""
    path = f"/{BUCKET}"
    # A subresource such as "lifecycle" is signed as "lifecycle=".
    query = f"{subresource}=" if subresource else ""
    headers = signed_headers(
        method, path, query, body, datetime.datetime.now(datetime.timezone.utc)
    )
    request = urllib.request.Request(
        URL + path + (f"?{query}" if query else ""),
        data=body or None,
        method=method,
        headers=headers,
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return response.status, response.read().decode(errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")


def wait_for_gateway():
    """Return the status of the bucket once the gateway answers."""
    deadline = time.monotonic() + 300
    while True:
        try:
            status, _ = call("HEAD")
            if status < 500:
                return status
            problem = f"status {status}"
        except OSError as e:
            problem = str(e)
        if time.monotonic() > deadline:
            fail(f"the object gateway at {URL} did not answer for 5 minutes: {problem}")
        print(f"waiting for the object gateway: {problem}", flush=True)
        time.sleep(5)


def ensure_bucket(status):
    if status == 200:
        print(f"bucket {BUCKET} exists", flush=True)
        return
    if status == 403:
        fail(
            f"the gateway refuses access to bucket {BUCKET}. Another user owns it, "
            "or the accessKey secret and the key in the object store's namespace "
            "differ."
        )
    if status != 404:
        fail(f"HEAD {BUCKET} answered {status}")
    print(f"creating bucket {BUCKET}", flush=True)
    status, text = call("PUT")
    if status == 409:
        fail(f"another user already owns a bucket named {BUCKET}. Set another bucket.")
    if status != 200:
        fail(f"creating bucket {BUCKET} answered {status}: {text}")


def lifecycle_document():
    """Return the lifecycle configuration as XML, or None for no rules."""
    actions = ""
    if LIFECYCLE["expireAfterDays"] is not None:
        actions += (
            f"<Expiration><Days>{LIFECYCLE['expireAfterDays']}</Days></Expiration>"
        )
    if LIFECYCLE["abortIncompleteUploadsAfterDays"] is not None:
        actions += (
            "<AbortIncompleteMultipartUpload><DaysAfterInitiation>"
            f"{LIFECYCLE['abortIncompleteUploadsAfterDays']}"
            "</DaysAfterInitiation></AbortIncompleteMultipartUpload>"
        )
    if not actions:
        return None
    return (
        '<LifecycleConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
        "<Rule><ID>kix</ID><Filter><Prefix></Prefix></Filter>"
        f"<Status>Enabled</Status>{actions}</Rule></LifecycleConfiguration>"
    ).encode()


def ensure_lifecycle():
    document = lifecycle_document()
    if document is None:
        status, text = call("DELETE", "lifecycle")
        if status not in (200, 204, 404):
            fail(f"removing the lifecycle rules of {BUCKET} answered {status}: {text}")
        print(f"bucket {BUCKET} has no lifecycle rules", flush=True)
        return
    status, text = call("PUT", "lifecycle", document)
    if status != 200:
        fail(f"setting the lifecycle rules of {BUCKET} answered {status}: {text}")
    print(f"set the lifecycle rules of {BUCKET}", flush=True)


def main():
    ensure_bucket(wait_for_gateway())
    ensure_lifecycle()
    print(f"bucket {BUCKET} is ready", flush=True)


if __name__ == "__main__":
    main()
