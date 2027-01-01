"""Tests for bucket.py against a stand-in for Garage's admin API.

Run: python3 -m unittest discover -s kix/packages/experimental/garage-bucket
"""

import importlib.util
import io
import json
import os
import unittest
import urllib.error
from contextlib import redirect_stderr
from pathlib import Path

os.environ.update(
    GARAGE_ADMIN_URL="http://admin.example:3903",
    GARAGE_ADMIN_TOKEN="token",
    BUCKET="media",
    ACCESS_KEY_ID="GK0123456789abcdef01234567",
    SECRET_ACCESS_KEY="s" * 64,
    KEY_NAME="apps/media",
    PERMISSIONS=json.dumps({"read": True, "write": True, "owner": False}),
    LIFECYCLE_RULES="[]",
    MAX_SIZE="null",
)


def load():
    spec = importlib.util.spec_from_file_location(
        "bucket", Path(__file__).with_name("bucket.py")
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def http_error(code):
    return urllib.error.HTTPError(
        "http://admin.example:3903", code, "error", {}, io.BytesIO(b"{}")
    )


class Garage:
    """The admin API calls bucket.py makes, over an in-memory state."""

    def __init__(self, key=None, deleted_key=False, rules=None, quotas=None):
        self.key = key
        self.deleted_key = deleted_key
        self.rules = rules or []
        self.quotas = quotas or {"maxSize": None, "maxObjects": None}
        self.calls = []

    def __call__(self, method, path, body=None, query=None):
        self.calls.append(path)
        if path == "/v2/GetClusterStatus":
            return {"nodes": []}
        if path == "/v2/GetBucketInfo":
            keys = []
            if self.key is not None:
                keys = [
                    {
                        "accessKeyId": self.key["accessKeyId"],
                        "permissions": self.key["permissions"],
                    }
                ]
            return {
                "id": "b1",
                "keys": keys,
                "lifecycleRules": self.rules,
                "quotas": self.quotas,
            }
        if path == "/v2/GetKeyInfo":
            if self.key is None:
                raise http_error(404)
            return self.key
        if path == "/v2/ImportKey":
            if self.deleted_key:
                raise http_error(409)
            self.key = {**body, "permissions": {}}
            return self.key
        if path == "/v2/AllowBucketKey":
            self.key["permissions"].update(body["permissions"])
            return {}
        if path == "/v2/UpdateBucket":
            self.rules = body.get("lifecycleRules", self.rules)
            self.quotas = body.get("quotas", self.quotas)
            return {}
        raise AssertionError(f"unexpected call {method} {path}")


def run(garage, **env):
    saved = {k: os.environ[k] for k in env}
    os.environ.update(env)
    try:
        bucket = load()
    finally:
        os.environ.update(saved)
    bucket.call = garage
    err = io.StringIO()
    with redirect_stderr(err):
        try:
            bucket.main()
            code = 0
        except SystemExit as e:
            code = e.code
    return code, err.getvalue()


class BucketTest(unittest.TestCase):
    def test_second_run_changes_nothing(self):
        garage = Garage()
        self.assertEqual(run(garage)[0], 0)
        garage.calls.clear()
        self.assertEqual(run(garage)[0], 0)
        writes = {
            "/v2/ImportKey",
            "/v2/AllowBucketKey",
            "/v2/DenyBucketKey",
            "/v2/UpdateBucket",
        }
        self.assertFalse(writes & set(garage.calls), garage.calls)

    def test_changed_secret_fails_and_keeps_the_key(self):
        garage = Garage(
            key={
                "accessKeyId": os.environ["ACCESS_KEY_ID"],
                "secretAccessKey": "other" * 4,
                "permissions": {"read": True, "write": True},
            }
        )
        code, err = run(garage)
        self.assertEqual(code, 1)
        self.assertIn("new accessKeyId", err)
        self.assertNotIn("/v2/DeleteKey", garage.calls)
        self.assertNotIn("/v2/ImportKey", garage.calls)

    def test_id_of_a_deleted_key_fails(self):
        code, err = run(Garage(deleted_key=True))
        self.assertEqual(code, 1)
        self.assertIn("never frees a key ID", err)

    def test_reader_leaves_lifecycle_rules_alone(self):
        rule = {"ID": "kix", "Status": "Enabled", "Expiration": {"Days": 7}}
        garage = Garage(rules=[rule])
        code, _ = run(
            garage,
            LIFECYCLE_RULES="null",
            PERMISSIONS=json.dumps({"read": True, "write": False, "owner": False}),
        )
        self.assertEqual(code, 0)
        self.assertNotIn("/v2/UpdateBucket", garage.calls)
        self.assertEqual(garage.rules, [rule])

    def test_quota_is_set_once_and_keeps_the_object_count(self):
        garage = Garage(quotas={"maxSize": None, "maxObjects": 5})
        self.assertEqual(run(garage, MAX_SIZE="1073741824")[0], 0)
        self.assertEqual(garage.quotas, {"maxSize": 1073741824, "maxObjects": 5})
        garage.calls.clear()
        self.assertEqual(run(garage, MAX_SIZE="1073741824")[0], 0)
        self.assertNotIn("/v2/UpdateBucket", garage.calls)

    def test_no_quota_leaves_the_one_there(self):
        garage = Garage(quotas={"maxSize": 7, "maxObjects": None})
        self.assertEqual(run(garage)[0], 0)
        self.assertEqual(garage.quotas["maxSize"], 7)


if __name__ == "__main__":
    unittest.main()
