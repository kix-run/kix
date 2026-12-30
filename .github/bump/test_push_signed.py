"""Tests for push-signed.py, with an API that keeps its objects in a real git repository."""

import base64
import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "push-signed.py"
IDENTITY = {
    "GIT_AUTHOR_NAME": "t",
    "GIT_AUTHOR_EMAIL": "t@example.com",
    "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@example.com",
}


def git(repo, *args, stdin=None, **env):
    done = subprocess.run(
        ["git", "-c", "commit.gpgsign=false", *args],
        cwd=repo,
        input=stdin,
        check=True,
        capture_output=True,
        env={**os.environ, **IDENTITY, **env},
    )
    return done.stdout.decode().strip()


class Api(http.server.BaseHTTPRequestHandler):
    """The part of GitHub's git API that push-signed.py uses."""

    def log_message(self, *args):
        pass

    def store(self, contents):
        return git(
            self.server.repo,
            "hash-object",
            "-w",
            "--stdin",
            "--no-filters",
            stdin=contents,
        )

    def blobs(self, body):
        return {"sha": self.store(base64.b64decode(body["content"]))}

    def trees(self, body):
        repo = self.server.repo
        env = {"GIT_INDEX_FILE": str(repo / "api-index")}
        git(repo, "read-tree", body["base_tree"], **env)
        for entry in body["tree"]:
            sha = (
                entry["sha"]
                if "sha" in entry
                else self.store(entry["content"].encode())
            )
            if sha is None:
                git(repo, "update-index", "--force-remove", entry["path"], **env)
            else:
                info = f"{entry['mode']},{sha},{entry['path']}"
                git(repo, "update-index", "--add", "--cacheinfo", info, **env)
        return {"sha": git(repo, "write-tree", **env)}

    def commits(self, body):
        parents = [arg for sha in body["parents"] for arg in ("-p", sha)]
        message = body["message"].encode()
        sha = git(
            self.server.repo, "commit-tree", body["tree"], *parents, stdin=message
        )
        signed = self.server.signs and not {"author", "committer"} & body.keys()
        reason = "valid" if signed else "unsigned"
        return {"sha": sha, "verification": {"verified": signed, "reason": reason}}

    def refs(self, body):
        if body["ref"] in self.server.refs:
            return None
        self.server.refs[body["ref"]] = body["sha"]
        return {}

    def answer(self, reply):
        self.send_response(422 if reply is None else 200)
        self.end_headers()
        self.wfile.write(json.dumps(reply or {}).encode())

    def body(self):
        return json.loads(self.rfile.read(int(self.headers["Content-Length"])))

    def do_POST(self):
        self.answer(getattr(self, self.path.rsplit("/", 1)[1])(self.body()))

    def do_PATCH(self):
        ref = self.path.split("/git/", 1)[1]
        known = ref in self.server.refs
        if known:
            self.server.refs[ref] = self.body()["sha"]
        self.answer({} if known else None)


class PushSigned(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Path(folder.name)
        git(self.repo, "init", "-q")
        # The file modes in these tests must not depend on the machine's git.
        git(self.repo, "config", "core.fileMode", "true")
        self.write("plain.txt", b"one\n")
        self.write("old.txt", b"old\n")
        self.base = self.commit("Base")

        self.api = http.server.HTTPServer(("127.0.0.1", 0), Api)
        self.api.repo, self.api.refs, self.api.signs = self.repo, {}, True
        threading.Thread(target=self.api.serve_forever, daemon=True).start()
        self.addCleanup(self.api.server_close)
        self.addCleanup(self.api.shutdown)

    def write(self, name, contents, mode=0o644):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents)
        path.chmod(mode)

    def commit(self, message):
        git(self.repo, "add", "-A", "--", ":!api-index")
        git(self.repo, "commit", "-q", "--no-verify", "-m", message)
        return git(self.repo, "rev-parse", "HEAD")

    def push(self, *options):
        return subprocess.run(
            [sys.executable, SCRIPT, *options, "o/r", "bump/a", self.base],
            cwd=self.repo,
            capture_output=True,
            text=True,
            env={
                **os.environ,
                "GH_TOKEN": "t",
                "GITHUB_API_URL": f"http://127.0.0.1:{self.api.server_port}",
            },
        )

    def pushed(self, ref="refs/heads/bump/a"):
        return self.api.refs[ref]

    def test_commits_arrive_with_their_modes_messages_and_deletions(self):
        self.write("clusters/test-a.data.sh", b"#!/bin/sh\n", 0o755)
        self.write("image.bin", b"\xff\x00\x01")
        self.write("nul.txt", b"a\0b")
        self.commit("Add a script\n\nIt writes data.")
        (self.repo / "old.txt").unlink()
        self.write("plain.txt", "zwei ü\r\n".encode(), 0o755)
        self.commit("Change the rest")
        done = self.push()
        self.assertEqual(done.returncode, 0, done.stderr)
        form = "--format=%T %s %b"
        self.assertEqual(
            git(self.repo, "log", form, f"{self.base}..{self.pushed()}"),
            git(self.repo, "log", form, f"{self.base}..HEAD"),
        )
        listing = git(self.repo, "ls-tree", "-r", self.pushed())
        self.assertRegex(listing, r"100755 blob \w+\tclusters/test-a.data.sh")
        self.assertRegex(listing, r"100755 blob \w+\tplain.txt")

    def test_a_symbolic_link_is_refused(self):
        (self.repo / "link").symlink_to("plain.txt")
        self.commit("Add a link")
        done = self.push()
        self.assertEqual(done.returncode, 1)
        self.assertIn("link with mode 120000", done.stderr)
        self.assertEqual(self.api.refs, {})

    def test_an_unsigned_commit_makes_no_branch(self):
        self.api.signs = False
        self.write("plain.txt", b"two\n")
        self.commit("Change")
        done = self.push()
        self.assertEqual(done.returncode, 1)
        self.assertIn("did not sign", done.stderr)
        self.assertEqual(self.api.refs, {})

    def test_an_existing_branch_moves_only_with_replace(self):
        self.api.refs["refs/heads/bump/a"] = self.base
        self.write("plain.txt", b"two\n")
        self.commit("Change")
        self.assertEqual(self.push().returncode, 1)
        self.assertEqual(self.pushed(), self.base)
        done = self.push("--replace")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotEqual(self.pushed(), self.base)


if __name__ == "__main__":
    unittest.main()
