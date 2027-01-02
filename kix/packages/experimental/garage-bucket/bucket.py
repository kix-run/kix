"""Make one Garage bucket and one access key match this instance's options.

Runs through the Garage admin API, and reads the current state before each
change, so a second run changes nothing:

1. Create the bucket by its global alias when no bucket has it.
2. Import the access key with its secret. Garage cannot change a key's
   secret, and never frees a key ID, even after the key is deleted, so a
   key with this ID and another secret, or a deleted one, fails the Job:
   rotate a key by giving a new `accessKeyId`.
3. Give the key exactly the permissions asked for on the bucket.
4. On an instance whose key may write, replace the bucket's lifecycle rules
   with the ones asked for, none included, when they differ, and read them
   back. A read-only instance gets null and leaves them alone.
5. Set the largest total size of the bucket's objects, when one is asked
   for. With null, whatever quota the bucket has stays.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

URL = os.environ["GARAGE_ADMIN_URL"].rstrip("/")
TOKEN = os.environ["GARAGE_ADMIN_TOKEN"]
BUCKET = os.environ["BUCKET"]
KEY_ID = os.environ["ACCESS_KEY_ID"]
KEY_SECRET = os.environ["SECRET_ACCESS_KEY"]
KEY_NAME = os.environ["KEY_NAME"]
PERMISSIONS = json.loads(os.environ["PERMISSIONS"])
LIFECYCLE = json.loads(os.environ["LIFECYCLE_RULES"])
MAX_SIZE = json.loads(os.environ["MAX_SIZE"])


def call(method, path, body=None, query=None):
    url = URL + path
    if query:
        url += "?" + urllib.parse.urlencode(query)
    req = urllib.request.Request(
        url,
        data=None if body is None else json.dumps(body).encode(),
        method=method,
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read()
    return json.loads(raw) if raw else None


def get_or_none(path, query):
    try:
        return call("GET", path, query=query)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise


def fail(message):
    print(f"garage-bucket: {message}", file=sys.stderr)
    sys.exit(1)


def wait_for_admin_api():
    deadline = time.monotonic() + 300
    while True:
        try:
            call("GET", "/v2/GetClusterStatus")
            return
        except urllib.error.HTTPError:
            # The API answered, so waiting will not change the answer.
            raise
        except (urllib.error.URLError, OSError) as e:
            if time.monotonic() > deadline:
                raise
            print(f"waiting for the admin API: {e}", flush=True)
            time.sleep(5)


def ensure_bucket():
    info = get_or_none("/v2/GetBucketInfo", {"globalAlias": BUCKET})
    if info is None:
        print(f"creating bucket {BUCKET}", flush=True)
        info = call("POST", "/v2/CreateBucket", {"globalAlias": BUCKET})
    return info


def ensure_key():
    key = get_or_none("/v2/GetKeyInfo", {"id": KEY_ID, "showSecretKey": "true"})
    if key is not None:
        if key.get("secretAccessKey") != KEY_SECRET:
            fail(
                f"Garage holds key {KEY_ID} with another secret, and cannot change "
                "a key's secret. To rotate the key, give the secret a new "
                "accessKeyId as well."
            )
        return
    print(f"importing key {KEY_ID}", flush=True)
    try:
        call(
            "POST",
            "/v2/ImportKey",
            {"accessKeyId": KEY_ID, "secretAccessKey": KEY_SECRET, "name": KEY_NAME},
        )
    except urllib.error.HTTPError as e:
        if e.code != 409:
            raise
        fail(
            f"Garage refuses key {KEY_ID}: a deleted key used that ID, and Garage "
            "never frees a key ID. Give the secret a new accessKeyId."
        )


def ensure_permissions(bucket_id):
    # Read the bucket again: importing the key may have run after the
    # first read.
    info = call("GET", "/v2/GetBucketInfo", query={"id": bucket_id})
    have = next(
        (k["permissions"] for k in info["keys"] if k["accessKeyId"] == KEY_ID),
        {"read": False, "write": False, "owner": False},
    )
    grant = {p: True for p, on in PERMISSIONS.items() if on and not have.get(p)}
    revoke = {p: True for p, on in PERMISSIONS.items() if not on and have.get(p)}
    if grant:
        print(f"allowing {sorted(grant)} on {BUCKET}", flush=True)
        call(
            "POST",
            "/v2/AllowBucketKey",
            {"bucketId": bucket_id, "accessKeyId": KEY_ID, "permissions": grant},
        )
    if revoke:
        print(f"denying {sorted(revoke)} on {BUCKET}", flush=True)
        call(
            "POST",
            "/v2/DenyBucketKey",
            {"bucketId": bucket_id, "accessKeyId": KEY_ID, "permissions": revoke},
        )


def lifecycle_of(bucket_id):
    info = call("GET", "/v2/GetBucketInfo", query={"id": bucket_id})
    return info.get("lifecycleRules") or []


def ensure_lifecycle(bucket_id):
    if LIFECYCLE is None:
        return
    if lifecycle_of(bucket_id) == LIFECYCLE:
        print(
            f"the {len(LIFECYCLE)} lifecycle rules on {BUCKET} already match",
            flush=True,
        )
        return
    print(f"setting {len(LIFECYCLE)} lifecycle rules on {BUCKET}", flush=True)
    call(
        "POST",
        "/v2/UpdateBucket",
        {"lifecycleRules": LIFECYCLE},
        query={"id": bucket_id},
    )
    stored = lifecycle_of(bucket_id)
    if stored != LIFECYCLE:
        fail(
            f"Garage stored the lifecycle rules {json.dumps(stored)}, not {json.dumps(LIFECYCLE)}"
        )


def quotas_of(bucket_id):
    info = call("GET", "/v2/GetBucketInfo", query={"id": bucket_id})
    return info.get("quotas") or {}


def ensure_max_size(bucket_id):
    if MAX_SIZE is None:
        return
    quotas = quotas_of(bucket_id)
    if quotas.get("maxSize") == MAX_SIZE:
        print(f"the quota of {BUCKET} already matches", flush=True)
        return
    print(f"limiting {BUCKET} to {MAX_SIZE} bytes", flush=True)
    # Garage replaces both quotas, so send the object count it has.
    call(
        "POST",
        "/v2/UpdateBucket",
        {"quotas": {"maxSize": MAX_SIZE, "maxObjects": quotas.get("maxObjects")}},
        query={"id": bucket_id},
    )
    stored = quotas_of(bucket_id).get("maxSize")
    if stored != MAX_SIZE:
        fail(f"Garage stored a quota of {stored} bytes, not {MAX_SIZE}")


def main():
    try:
        wait_for_admin_api()
        bucket = ensure_bucket()
        ensure_key()
        ensure_permissions(bucket["id"])
        ensure_lifecycle(bucket["id"])
        ensure_max_size(bucket["id"])
    except urllib.error.HTTPError as e:
        fail(f"{e.url} answered {e.code}: {e.read().decode(errors='replace')}")
    print(f"bucket {BUCKET} is ready for key {KEY_ID}", flush=True)


if __name__ == "__main__":
    main()
