#!/usr/bin/env python3
"""Upload a directory as a `bunny sites` deploy, with many uploads in flight.

The bunny CLI (`bunny sites deploy`) uploads 8 files at a time, and each
upload waits about 650 ms on bunny's storage, so a 5,700-file site takes
about 8 minutes. This script does only the upload, with more in flight, and
records the deploy in the site state (`_bunny/site.json`) the way the CLI
does. `bunny sites deployments publish <id>` then makes it live, and the
CLI's rollback and prune keep working.

Usage: upload.py SITE_DIR STORAGE_ZONE_ID [--concurrency N] [--deploy-id ID] [--not-found 404|spa]
Reads the API key from BUNNYNET_API_KEY. Prints the deploy id on stdout.
"""

import argparse
import concurrent.futures
import datetime
import hashlib
import http.client
import json
import os
import sys
import threading
import time
import urllib.parse
import urllib.request

API = "https://api.bunny.net"
STATE_PATH = "_bunny/site.json"
ALLOWED_DOT_ENTRIES = {".well-known"}


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def api_get(path):
    req = urllib.request.Request(
        API + path,
        headers={
            "AccessKey": os.environ["BUNNYNET_API_KEY"],
            "Accept": "application/json",
        },
    )
    with urllib.request.urlopen(req) as r:
        return json.load(r)


def walk(root):
    # Same skip rule as the CLI: dot entries other than .well-known are not deployed.
    out = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(
            d for d in dirnames if not d.startswith(".") or d in ALLOWED_DOT_ENTRIES
        )
        for f in sorted(filenames):
            if f.startswith(".") and f not in ALLOWED_DOT_ENTRIES:
                continue
            absp = os.path.join(dirpath, f)
            if not os.path.isfile(absp):
                continue
            out.append((os.path.relpath(absp, root).replace(os.sep, "/"), absp))
    return out


def sha256_file(absp):
    h = hashlib.sha256()
    with open(absp, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def content_hash_id(files):
    # The CLI's contentHashId: sha256 over sorted "path\0sha256\n" lines, first 12 hex chars.
    h = hashlib.sha256()
    for path, sha in sorted(files, key=lambda f: f[0].encode("utf-16-be")):
        h.update(f"{path}\0{sha.lower()}\n".encode())
    return h.hexdigest()[:12]


class Storage:
    def __init__(self, host, zone, password):
        self.host, self.zone, self.password = host, zone, password
        self.local = threading.local()

    def _conn(self):
        if getattr(self.local, "conn", None) is None:
            self.local.conn = http.client.HTTPSConnection(self.host, timeout=60)
        return self.local.conn

    def request(self, method, path, body=None, headers=None):
        url = "/" + self.zone + "/" + urllib.parse.quote(path)
        h = {"AccessKey": self.password, **(headers or {})}
        for attempt in range(4):
            try:
                conn = self._conn()
                conn.request(method, url, body=body, headers=h)
                r = conn.getresponse()
                data = r.read()
                if r.status >= 500 or r.status == 429:
                    raise RuntimeError(
                        f"{method} {path}: HTTP {r.status} {data[:200]!r}"
                    )
                return r.status, data
            except (OSError, http.client.HTTPException, RuntimeError) as e:
                self.local.conn = None
                if attempt == 3:
                    raise
                log(f"retry {attempt + 1} {method} {path}: {e}")
                time.sleep(0.5 * 2**attempt)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("site_dir")
    p.add_argument("storage_zone_id", type=int)
    p.add_argument("--concurrency", type=int, default=64)
    p.add_argument("--deploy-id")
    p.add_argument("--not-found", choices=["404", "spa"], default="404")
    a = p.parse_args()

    zone = api_get(f"/storagezone/{a.storage_zone_id}")
    storage = Storage(zone["StorageHostname"], zone["Name"], zone["Password"])

    status, raw = storage.request("GET", STATE_PATH)
    if status != 200:
        sys.exit(
            f"{STATE_PATH} not found in storage zone {zone['Name']} (HTTP {status}): create the site with `bunny sites create` first"
        )
    state = json.loads(raw)
    etag = hashlib.sha256(raw).hexdigest()

    t0 = time.time()
    local = walk(a.site_dir)
    with concurrent.futures.ThreadPoolExecutor(a.concurrency) as ex:
        shas = list(ex.map(sha256_file, [absp for _, absp in local]))
    files = [(path, absp, sha) for (path, absp), sha in zip(local, shas)]
    total_bytes = sum(os.path.getsize(absp) for _, absp, _ in files)
    content_hash = content_hash_id([(path, sha) for path, _, sha in files])
    deploy_id = a.deploy_id or content_hash
    log(
        f"{len(files)} files, {total_bytes} bytes, content hash {content_hash}, hashed in {time.time() - t0:.1f}s"
    )

    same = [d for d in state["deploys"] if d.get("contentHash") == content_hash]
    if same:
        log(f"deploy {same[0]['id']} already holds this content; nothing to upload")
        print(same[0]["id"])
        return
    if any(d["id"] == deploy_id for d in state["deploys"]):
        sys.exit(
            f"deploy {deploy_id} already exists with different content; pick another --deploy-id"
        )

    t0 = time.time()
    done = 0
    lock = threading.Lock()

    def upload(f):
        nonlocal done
        path, absp, sha = f
        with open(absp, "rb") as fh:
            body = fh.read()
        status, data = storage.request(
            "PUT",
            f"deploys/{deploy_id}/{path}",
            body,
            {"Checksum": sha.upper(), "Content-Type": "application/octet-stream"},
        )
        if status != 201:
            raise RuntimeError(
                f"PUT deploys/{deploy_id}/{path}: HTTP {status} {data[:200]!r}"
            )
        with lock:
            done += 1
            if done % 500 == 0:
                log(
                    f"  {done}/{len(files)} uploaded, {done / (time.time() - t0):.0f} files/s"
                )

    with concurrent.futures.ThreadPoolExecutor(a.concurrency) as ex:
        list(ex.map(upload, files))
    log(
        f"uploaded {len(files)} files in {time.time() - t0:.1f}s ({len(files) / (time.time() - t0):.0f} files/s, concurrency {a.concurrency})"
    )

    record = {
        "id": deploy_id,
        "createdAt": datetime.datetime.now(datetime.timezone.utc)
        .isoformat(timespec="milliseconds")
        .replace("+00:00", "Z"),
        "notFound": a.not_found,
        "source": "custom" if a.deploy_id else "content",
        "contentHash": content_hash,
        "files": len(files),
        "bytes": total_bytes,
    }
    # Re-read before writing, as the CLI does, so a concurrent writer's records are kept.
    status, raw_now = storage.request("GET", STATE_PATH)
    if hashlib.sha256(raw_now).hexdigest() != etag:
        state = json.loads(raw_now)
    state["deploys"] = [record] + [d for d in state["deploys"] if d["id"] != deploy_id]
    status, data = storage.request(
        "PUT",
        STATE_PATH,
        json.dumps(state, indent=2).encode(),
        {"Content-Type": "application/json"},
    )
    if status != 201:
        sys.exit(f"PUT {STATE_PATH}: HTTP {status} {data[:200]!r}")
    log(
        f"recorded deploy {deploy_id}; publish it with: bunny sites deployments publish {deploy_id} --force"
    )
    print(deploy_id)


if __name__ == "__main__":
    main()
