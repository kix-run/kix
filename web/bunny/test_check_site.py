"""Tests for check-site.py. Run: python3 -m unittest discover -s web/bunny"""

import contextlib
import http.server
import importlib.util
import io
import os
import tempfile
import threading
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "check_site", os.path.join(HERE, "check-site.py")
)
check_site = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check_site)


class Site(http.server.BaseHTTPRequestHandler):
    # Path to the answers it gives in turn. The last one repeats.
    answers = {}
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        left = self.answers[self.path]
        status, body = left.pop(0) if len(left) > 1 else left[0]
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class CheckSite(unittest.TestCase):
    def setUp(self):
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.base = f"https://127.0.0.1:{server.server_port}"

        https, waits = check_site.http.client.HTTPSConnection, check_site.RETRY_WAITS
        check_site.http.client.HTTPSConnection = check_site.http.client.HTTPConnection
        check_site.RETRY_WAITS = (0, 0, 0)

        def restore():
            check_site.http.client.HTTPSConnection = https
            check_site.RETRY_WAITS = waits

        self.addCleanup(restore)

    def failures(self, *answers):
        """Return how many of one staged file's comparisons fail."""
        Site.answers = {"/a.txt": list(answers), "/": [(200, b"home")]}
        with (
            tempfile.TemporaryDirectory() as stage,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            for name, body in (("a.txt", b"right"), ("index.html", b"home")):
                with open(os.path.join(stage, name), "wb") as f:
                    f.write(body)
            return check_site.compare_stage(self.base, stage, 2)

    def test_a_short_gateway_error_is_no_failure(self):
        self.assertEqual(self.failures((502, b""), (504, b""), (200, b"right")), 0)

    def test_an_address_that_keeps_failing_is_a_failure(self):
        self.assertEqual(self.failures((502, b"")), 1)

    def test_a_wrong_file_is_a_failure_at_once(self):
        self.assertEqual(self.failures((200, b"wrong"), (200, b"right")), 1)

    def test_a_missing_file_is_a_failure_at_once(self):
        self.assertEqual(self.failures((404, b""), (200, b"right")), 1)

    def test_a_wrong_file_after_a_gateway_error_is_a_failure(self):
        self.assertEqual(self.failures((502, b""), (200, b"wrong")), 1)

    def test_a_routing_check_asks_again(self):
        Site.answers = {"/x": [(503, b""), (301, b"")]}
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(check_site.get(self.base, "/x")[0], 301)
