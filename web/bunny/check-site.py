#!/usr/bin/env python3
"""Check that a host serves kix.run the way kix.run's Cloudflare Worker does.

Usage: check-site.py BASE_URL [--deploy ID] [--reference URL] [--stage DIR]
                     [--connections N]

BASE_URL is the host under test, such as the Bunny site's b-cdn.net address.
With --reference, such as https://kix.run, the release files are compared
byte for byte with that host's. With --stage, every file of the staged site
directory is also fetched from BASE_URL and compared with the local bytes;
an index.html is fetched at its folder URL. With --deploy, the checks start
once BASE_URL names that deploy in its X-Site-Deploy header: just after a
publish, some edge servers still serve the deploy before for a few seconds.
Exits 1 when any check fails.
"""

import argparse
import concurrent.futures
import hashlib
import http.client
import os
import sys
import threading
import time
import urllib.parse

MD = "text/markdown"
HTML = "text/html,application/xhtml+xml,*/*;q=0.8"
PAGES_DEFAULT_HEADERS = {
    "access-control-allow-origin": "*",
    "referrer-policy": "strict-origin-when-cross-origin",
    "x-content-type-options": "nosniff",
}


def get(base, path, accept=None):
    conn = http.client.HTTPSConnection(urllib.parse.urlsplit(base).netloc, timeout=30)
    headers = {"User-Agent": "kix-site-check"}
    if accept is not None:
        headers["Accept"] = accept
    conn.request("GET", path, headers=headers)
    r = conn.getresponse()
    body = r.read()
    result = r.status, {k.lower(): v for k, v in r.getheaders()}, body
    conn.close()
    return result


class Checks:
    def __init__(self, base, reference, signed):
        self.base, self.reference, self.signed, self.failures = (
            base,
            reference,
            signed,
            0,
        )

    def check(
        self,
        label,
        path,
        accept=None,
        status=None,
        ctype=None,
        vary=None,
        location=None,
        starts=None,
        same_as_reference=False,
    ):
        s, h, body = get(self.base, path, accept)
        bad = []
        if status is not None and s != status:
            bad.append(f"status {s}, wanted {status}")
        if ctype and ctype not in h.get("content-type", ""):
            bad.append(f"content-type {h.get('content-type')!r}")
        if vary and vary not in h.get("vary", ""):
            bad.append(f"vary {h.get('vary')!r}")
        # Compare the path only, since a host may give an absolute URL.
        got = urllib.parse.urlsplit(h.get("location", ""))
        if location is not None and location.startswith("/"):
            got_location = urllib.parse.urlunsplit(
                ("", "", got.path, got.query, got.fragment)
            )
        else:
            got_location = h.get("location")
        if location is not None and got_location != location:
            bad.append(f"location {h.get('location')!r}")
        if starts and not body.lstrip().startswith(starts.encode()):
            bad.append(f"body starts {body[:30]!r}")
        if (
            same_as_reference
            and self.reference
            and get(self.reference, path, accept)[2] != body
        ):
            bad.append(f"differs from {self.reference}")
        self.failures += bool(bad)
        print(f"{'FAIL' if bad else 'ok':<5} {label:<44} {path}  {'; '.join(bad)}")

    def run(self):
        c = self.check
        # Markdown is asked for first, twice over: if the cache kept one copy
        # per URL, browsers would get Markdown on the second round.
        for _ in range(2):
            c(
                "docs page as Markdown",
                "/docs/concepts/the-dependency-graph/",
                MD,
                200,
                "text/markdown",
                "Accept",
                starts="#",
            )
            c(
                "docs page as HTML",
                "/docs/concepts/the-dependency-graph/",
                HTML,
                200,
                "text/html",
                "Accept",
                starts="<!DOCTYPE",
            )
            c("main docs root as Markdown", "/docs/main/", MD, 200, "text/markdown")
            c("docs root as Markdown", "/docs/", MD, 200, "text/markdown")
            c("site root as Markdown", "/", MD, 200)
            c("site root as HTML", "/", HTML, 200, "text/html", starts="<!DOCTYPE")
        c(
            "old /explanation/ route",
            "/docs/explanation/the-dependency-graph/",
            None,
            301,
            location="/docs/concepts/the-dependency-graph/",
        )
        c(
            "old /explanation/ route on main",
            "/docs/main/explanation/x/",
            None,
            301,
            location="/docs/main/concepts/x/",
        )
        c(
            "folder URL without its slash",
            "/docs/concepts/the-dependency-graph",
            HTML,
            308,
            location="/docs/concepts/the-dependency-graph/",
        )
        c(
            "old coding agents page",
            "/docs/working-with-coding-agents/",
            HTML,
            301,
            location="/docs/#working-with-coding-agents",
        )
        c(
            "release download",
            "/download/0.11.0/kix-x86_64-linux.tar.gz",
            None,
            302,
            location="https://github.com/kix-run/kix-releases/releases/download/v0.11.0/kix-x86_64-linux.tar.gz",
        )
        c("install script", "/install", None, 200, "text/plain", starts="#!")
        c(
            "release index",
            "/releases/index.json",
            None,
            200,
            "application/json",
            same_as_reference=True,
        )
        # A build from a branch has no signed index.
        c(
            "release index signature",
            "/releases/index.json.sig",
            None,
            200 if self.signed else 404,
            same_as_reference=self.signed,
        )
        c("search script", "/docs/pagefind/pagefind.js", None, 200, "javascript")
        c("llms.txt", "/docs/llms.txt", None, 200, "text/plain")
        c("missing page", "/nope/", HTML, 404, "text/html")
        c("missing docs page", "/docs/nope/", HTML, 404, "text/html")
        c("Cloudflare Worker file", "/_worker.js", None, 404)
        s, h, _ = get(self.base, "/docs/")
        missing = [k for k, v in PAGES_DEFAULT_HEADERS.items() if h.get(k) != v]
        self.failures += bool(missing)
        print(
            f"{'FAIL' if missing else 'ok':<5} {'Pages default headers':<44} /docs/  {'missing ' + ', '.join(missing) if missing else ''}"
        )


def url_for(rel):
    if rel == "index.html":
        return "/"
    if rel.endswith("/index.html"):
        return "/" + rel[: -len("index.html")]
    return "/" + rel


def compare_stage(base, stage, connections):
    files = sorted(
        os.path.relpath(os.path.join(d, f), stage).replace(os.sep, "/")
        for d, _, fs in os.walk(stage)
        for f in fs
    )
    local = threading.local()

    def fetch(rel):
        if getattr(local, "conn", None) is None:
            local.conn = http.client.HTTPSConnection(
                urllib.parse.urlsplit(base).netloc, timeout=30
            )
        try:
            local.conn.request(
                "GET",
                urllib.parse.quote(url_for(rel)),
                headers={"User-Agent": "kix-site-check"},
            )
            r = local.conn.getresponse()
            body = r.read()
        except (OSError, http.client.HTTPException) as e:
            local.conn = None
            return rel, type(e).__name__, False
        want = hashlib.sha256(open(os.path.join(stage, rel), "rb").read()).digest()
        return rel, r.status, hashlib.sha256(body).digest() == want

    with concurrent.futures.ThreadPoolExecutor(connections) as ex:
        bad = [
            (rel, s) for rel, s, same in ex.map(fetch, files) if s != 200 or not same
        ]
    print(f"{len(files)} staged files fetched, {len(bad)} differ")
    for rel, s in bad[:40]:
        print(f"  {s} {url_for(rel)}")
    return len(bad)


def wait_for_deploy(base, deploy, timeout=120):
    deadline = time.monotonic() + timeout
    while True:
        _, h, _ = get(base, "/")
        live = h.get("x-site-deploy")
        if live == deploy:
            print(f"ok    {base} serves deploy {deploy}")
            return True
        if time.monotonic() > deadline:
            print(
                f"FAIL  {base} still serves deploy {live} after {timeout}s, not {deploy}"
            )
            return False
        time.sleep(2)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("base_url")
    p.add_argument("--deploy")
    p.add_argument("--reference")
    p.add_argument("--stage")
    # Stay under the pull zone's connections-per-IP limit, or the extra
    # connections stall until they time out.
    p.add_argument("--connections", type=int, default=8)
    a = p.parse_args()
    base = a.base_url.rstrip("/")
    if a.deploy and not wait_for_deploy(base, a.deploy):
        sys.exit(1)
    signed = not a.stage or os.path.exists(
        os.path.join(a.stage, "releases", "index.json.sig")
    )
    checks = Checks(base, a.reference.rstrip("/") if a.reference else None, signed)
    checks.run()
    failures = checks.failures
    if a.stage:
        failures += compare_stage(base, a.stage, a.connections)
    print("failures:", failures)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
