#!/usr/bin/env python3
"""Verify that BASE_URL serves kix.run with the expected routing, headers, and files.

Usage: check-site.py BASE_URL [--deploy ID] [--reference URL] [--stage DIR]
                     [--connections N]

BASE_URL is the host to check, such as a Bunny pull zone's b-cdn.net URL.
--deploy ID waits until BASE_URL returns ID in the X-Site-Deploy header before
running checks, because edge servers can serve the previous deploy for a few
seconds after a publish.
--reference URL compares /releases/index.json (and index.json.sig, when signed)
byte for byte against URL (for example, https://kix.run).
--stage DIR fetches every file in DIR from BASE_URL (requesting each index.html
at its folder URL) and compares it byte for byte with the local file.
A 500, 502, 503, 504, or lost connection does not show what the site serves, so
the script asks for that URL up to three more times. A wrong answer counts as a
failure at once.
Exits with status 1 if any check fails.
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
# Seconds to wait before asking again for a URL that gave no answer.
RETRY_WAITS = (5, 15, 30)
PAGES_DEFAULT_HEADERS = {
    "access-control-allow-origin": "*",
    "referrer-policy": "strict-origin-when-cross-origin",
    "x-content-type-options": "nosniff",
}


def is_no_answer(status):
    """Return whether a request ended without the site's own answer.

    `status` is an HTTP status, or the name of a connection error.
    """
    return isinstance(status, str) or status in (500, 502, 503, 504)


def get(base, path, accept=None):
    for wait in RETRY_WAITS:
        try:
            result = get_once(base, path, accept)
        except (OSError, http.client.HTTPException) as e:
            status = type(e).__name__
        else:
            status = result[0]
            if not is_no_answer(status):
                return result
        print(f"{status} {path}, asking again in {wait}s")
        time.sleep(wait)
    return get_once(base, path, accept)


def get_once(base, path, accept):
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
            bad.append(f"status {s}, expected {status}")
        if ctype and ctype not in h.get("content-type", ""):
            bad.append(f"content-type {h.get('content-type')!r}, expected {ctype!r}")
        if vary and vary not in h.get("vary", ""):
            bad.append(f"vary {h.get('vary')!r}, expected {vary!r}")
        # Compare the path only, since a host may give an absolute URL.
        got = urllib.parse.urlsplit(h.get("location", ""))
        if location is not None and location.startswith("/"):
            got_location = urllib.parse.urlunsplit(
                ("", "", got.path, got.query, got.fragment)
            )
        else:
            got_location = h.get("location")
        if location is not None and got_location != location:
            bad.append(f"location {h.get('location')!r}, expected {location!r}")
        if starts and not body.lstrip().startswith(starts.encode()):
            bad.append(f"body starts with {body[:30]!r}, expected {starts!r}")
        if (
            same_as_reference
            and self.reference
            and get(self.reference, path, accept)[2] != body
        ):
            bad.append(f"body differs from {self.reference}")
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
            "legacy /explanation/ redirect",
            "/docs/explanation/the-dependency-graph/",
            None,
            301,
            location="/docs/concepts/the-dependency-graph/",
        )
        c(
            "legacy /explanation/ redirect on main",
            "/docs/main/explanation/x/",
            None,
            301,
            location="/docs/main/concepts/x/",
        )
        c(
            "folder URL without trailing slash",
            "/docs/concepts/the-dependency-graph",
            HTML,
            308,
            location="/docs/concepts/the-dependency-graph/",
        )
        c(
            "legacy coding-agents redirect",
            "/docs/working-with-coding-agents/",
            HTML,
            301,
            location="/docs/#working-with-coding-agents",
        )
        c(
            "release download redirect",
            "/download/0.11.0/kix-x86_64-linux.tar.gz",
            None,
            302,
            location="https://github.com/kix-run/kix/releases/download/v0.11.0/kix-x86_64-linux.tar.gz",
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
        c("llms.txt to a Markdown client", "/docs/llms.txt", MD, 200, "text/plain")
        c("missing page", "/nope/", HTML, 404, "text/html")
        c("missing docs page", "/docs/nope/", HTML, 404, "text/html")
        c("Cloudflare Worker script not served", "/_worker.js", None, 404)
        s, h, _ = get(self.base, "/docs/")
        missing = [k for k, v in PAGES_DEFAULT_HEADERS.items() if h.get(k) != v]
        self.failures += bool(missing)
        print(
            f"{'FAIL' if missing else 'ok':<5} {'Cloudflare Pages default headers':<44} /docs/  {'missing or wrong: ' + ', '.join(missing) if missing else ''}"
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
        with open(os.path.join(stage, rel), "rb") as f:
            want = hashlib.sha256(f.read()).digest()
        return rel, r.status, hashlib.sha256(body).digest() == want

    bad, ask = [], files
    with concurrent.futures.ThreadPoolExecutor(connections) as ex:
        for wait in (*RETRY_WAITS, None):
            results = list(ex.map(fetch, ask))
            no_answer = [(rel, s) for rel, s, _ in results if is_no_answer(s)]
            bad += [
                (rel, s)
                for rel, s, same in results
                if not is_no_answer(s) and (s != 200 or not same)
            ]
            if wait is None or not no_answer:
                break
            print(f"No answer for {len(no_answer)} files, asking again in {wait}s")
            for rel, s in no_answer[:40]:
                print(f"  {s} {url_for(rel)}")
            time.sleep(wait)
            ask = [rel for rel, _ in no_answer]
    bad += no_answer
    print(f"Checked {len(files)} staged files: {len(bad)} failed or differed")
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
                f"FAIL  Timed out after {timeout}s waiting for {base} to serve deploy {deploy} (last X-Site-Deploy: {live}); skipped site checks"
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
