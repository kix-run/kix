"""Tests for bucket.py against a stand-in for Ceph's object gateway.

Run: python3 -m unittest discover -s kix/packages/experimental/ceph-object-bucket
"""

import datetime
import importlib.util
import io
import json
import os
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

os.environ.update(
    S3_URL="http://gateway.example:80",
    S3_REGION="us-east-1",
    BUCKET="media",
    ACCESS_KEY_ID="AKIDEXAMPLE",
    SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    LIFECYCLE=json.dumps(
        {"expireAfterDays": None, "abortIncompleteUploadsAfterDays": None}
    ),
)


def load():
    spec = importlib.util.spec_from_file_location(
        "ceph_bucket", Path(__file__).with_name("bucket.py")
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Gateway:
    """The S3 calls bucket.py makes, over an in-memory state."""

    def __init__(self, head=404, create=200, lifecycle=200):
        self.head = head
        self.create = create
        self.lifecycle = lifecycle
        self.calls = []

    def __call__(self, method, subresource="", body=b""):
        self.calls.append((method, subresource, body.decode()))
        if method == "HEAD":
            return self.head, ""
        if subresource == "lifecycle":
            return (204 if method == "DELETE" else self.lifecycle), "lifecycle answer"
        return self.create, "create answer"


class BucketTest(unittest.TestCase):
    def run_main(self, gateway, expire=None, abort=None):
        module = load()
        module.call = gateway
        module.LIFECYCLE = {
            "expireAfterDays": expire,
            "abortIncompleteUploadsAfterDays": abort,
        }
        err = io.StringIO()
        code = 0
        with redirect_stderr(err), redirect_stdout(io.StringIO()):
            try:
                module.main()
            except SystemExit as e:
                code = e.code
        return code, err.getvalue()

    def test_creates_a_missing_bucket(self):
        gateway = Gateway(head=404)
        self.assertEqual(self.run_main(gateway), (0, ""))
        self.assertEqual(
            [c[:2] for c in gateway.calls],
            [("HEAD", ""), ("PUT", ""), ("DELETE", "lifecycle")],
        )

    def test_leaves_an_existing_bucket(self):
        gateway = Gateway(head=200)
        self.assertEqual(self.run_main(gateway), (0, ""))
        self.assertNotIn(("PUT", ""), [c[:2] for c in gateway.calls])

    def test_refuses_a_bucket_of_another_user(self):
        for gateway in (Gateway(head=403), Gateway(head=404, create=409)):
            code, err = self.run_main(gateway)
            self.assertEqual(code, 1)
            self.assertIn("media", err)
            self.assertNotIn("lifecycle", [c[1] for c in gateway.calls])

    def test_sets_lifecycle_rules(self):
        gateway = Gateway(head=200)
        self.assertEqual(self.run_main(gateway, expire=7, abort=1), (0, ""))
        method, subresource, body = gateway.calls[-1]
        self.assertEqual((method, subresource), ("PUT", "lifecycle"))
        self.assertIn("<Expiration><Days>7</Days></Expiration>", body)
        self.assertIn("<DaysAfterInitiation>1</DaysAfterInitiation>", body)

    def test_fails_when_the_gateway_refuses_the_rules(self):
        code, err = self.run_main(Gateway(head=200, lifecycle=400), expire=7)
        self.assertEqual(code, 1)
        self.assertIn("400", err)

    def test_signs_the_content_type(self):
        # Ceph answers 403 when a request has a content type and does not
        # sign it.
        headers = load().signed_headers(
            "PUT",
            "/media",
            "lifecycle=",
            b"<LifecycleConfiguration/>",
            datetime.datetime(2026, 1, 2, 3, 4, 5, tzinfo=datetime.timezone.utc),
        )
        self.assertEqual(headers["content-type"], "application/xml")
        self.assertIn(
            "SignedHeaders=content-md5;content-type;", headers["authorization"]
        )

    def test_signature_is_stable(self):
        # Computed with botocore 1.42.31 for the same request, key, and time.
        module = load()
        headers = module.signed_headers(
            "PUT",
            "/media",
            "lifecycle=",
            b"",
            datetime.datetime(2026, 1, 2, 3, 4, 5, tzinfo=datetime.timezone.utc),
        )
        self.assertEqual(headers["x-amz-date"], "20260102T030405Z")
        self.assertIn(
            "Credential=AKIDEXAMPLE/20260102/us-east-1/s3/aws4_request",
            headers["authorization"],
        )
        self.assertTrue(
            headers["authorization"].endswith(
                "Signature=df77a79f56bdb573735d678a689a1e9f"
                "3439e99e0091630f2bc32b414c793d60"
            )
        )


if __name__ == "__main__":
    unittest.main()
