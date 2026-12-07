#!/usr/bin/env python3
"""Upload, publish and prune kix.run's deploys on bunny.net.

The monorepo's Terraform (li0's kix-run component) makes the site: a storage
zone that holds every deploy under deploys/<id>/, and a pull zone whose
"Serve the live deploy" Edge Rule points at one of them. This script does
what CI owns:

  upload SITE_DIR      upload a build to deploys/<id>/, where <id> is a hash
                       of its files, and print the id. A deploy that is
                       already there is not uploaded again.
  publish ID           point the rule at deploys/ID/ and purge the pull
                       zone's cache. Prints the deploy that was live before,
                       so publishing that one undoes it. ID "none" is the
                       empty folder Terraform starts the rule on.
  live                 print the live deploy.
  prune --keep N       delete all but the newest N deploys, and never the
                       live one.
  deploy-script FILE   upload the middleware script's bundle and publish it,
                       if it differs from the code the script runs.

The environment names the site and holds its credentials:

  BUNNY_SITE              JSON from the Terraform component: storage_zone,
                          storage_hostname, pullzone_id, script_id, rule_id.
  BUNNY_STORAGE_PASSWORD  the storage zone's password (upload, prune).
  BUNNY_API_KEY           a scoped key that can update and purge the pull
                          zone and deploy the script (publish, live,
                          deploy-script).
"""

import argparse
import concurrent.futures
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
DEPLOYS = "deploys"
# uploaded/<id> marks a deploy whose upload finished. It lives outside
# deploys/, where the pull zone never serves from.
UPLOADED = "uploaded"
DEPLOY_HEADER = "X-Site-Deploy"
# Terraform creates the rule on deploys/none/, which holds nothing. Publishing
# it takes the site back to before its first deploy.
NO_DEPLOY = "none"
# Bunny's storage API takes about 650 ms per upload, so many in flight.
UPLOAD_CONCURRENCY = 128


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def site():
    return json.loads(os.environ["BUNNY_SITE"])


def api(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        API + path,
        method=method,
        data=data,
        headers={
            "AccessKey": os.environ["BUNNY_API_KEY"],
            "Accept": "application/json",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req) as r:
        raw = r.read()
    return json.loads(raw) if raw else None


class Storage:
    """Bunny's storage API, one keep-alive connection per thread."""

    def __init__(self, s):
        self.host = s["storage_hostname"]
        self.zone = s["storage_zone"]
        self.password = os.environ["BUNNY_STORAGE_PASSWORD"]
        self.local = threading.local()

    def request(self, method, path, body=None, headers=None):
        url = "/" + self.zone + "/" + urllib.parse.quote(path)
        h = {"AccessKey": self.password, **(headers or {})}
        for attempt in range(4):
            try:
                if getattr(self.local, "conn", None) is None:
                    self.local.conn = http.client.HTTPSConnection(self.host, timeout=60)
                self.local.conn.request(method, url, body=body, headers=h)
                r = self.local.conn.getresponse()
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

    def list_dir(self, path):
        status, data = self.request("GET", path.rstrip("/") + "/")
        if status == 404:
            return []
        if status != 200:
            sys.exit(f"GET {path}/: HTTP {status} {data[:200]!r}")
        return json.loads(data)


def walk(root):
    """Every file to deploy, as (path in the site, path on disk). Dot entries are skipped, but .well-known is kept."""
    out = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(
            d for d in dirnames if not d.startswith(".") or d == ".well-known"
        )
        for f in sorted(filenames):
            if f.startswith("."):
                continue
            absp = os.path.join(dirpath, f)
            if os.path.isfile(absp):
                out.append((os.path.relpath(absp, root).replace(os.sep, "/"), absp))
    return out


def sha256_file(absp):
    h = hashlib.sha256()
    with open(absp, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def upload(args):
    storage = Storage(site())
    local = walk(args.site_dir)
    with concurrent.futures.ThreadPoolExecutor(32) as ex:
        shas = list(ex.map(sha256_file, [absp for _, absp in local]))
    h = hashlib.sha256()
    for (path, _), sha in sorted(zip(local, shas)):
        h.update(f"{path}\0{sha}\n".encode())
    deploy_id = h.hexdigest()[:12]
    log(f"{len(local)} files, deploy {deploy_id}")

    # The marker is written last. An upload that stopped part way has none,
    # and is uploaded again.
    marker = f"{UPLOADED}/{deploy_id}"
    status, _ = storage.request("GET", marker)
    if status == 200:
        log(f"deploy {deploy_id} is already uploaded")
        print(deploy_id)
        return

    t0 = time.time()
    done = 0
    lock = threading.Lock()

    def put(item):
        nonlocal done
        (path, absp), sha = item
        with open(absp, "rb") as fh:
            body = fh.read()
        status, data = storage.request(
            "PUT",
            f"{DEPLOYS}/{deploy_id}/{path}",
            body,
            {"Checksum": sha.upper(), "Content-Type": "application/octet-stream"},
        )
        if status != 201:
            raise RuntimeError(
                f"PUT {DEPLOYS}/{deploy_id}/{path}: HTTP {status} {data[:200]!r}"
            )
        with lock:
            done += 1
            if done % 1000 == 0:
                log(f"  {done}/{len(local)} uploaded")

    with concurrent.futures.ThreadPoolExecutor(UPLOAD_CONCURRENCY) as ex:
        list(ex.map(put, zip(local, shas)))
    status, data = storage.request("PUT", marker, b"", {"Content-Type": "text/plain"})
    if status != 201:
        sys.exit(f"PUT {marker}: HTTP {status} {data[:200]!r}")
    log(f"uploaded {len(local)} files in {time.time() - t0:.0f}s")
    print(deploy_id)


def live_rule(s):
    zone = api("GET", f"/pullzone/{s['pullzone_id']}")
    for rule in zone["EdgeRules"]:
        if rule["Guid"] == s["rule_id"]:
            return rule
    sys.exit(
        f"Pull zone {s['pullzone_id']} has no rule {s['rule_id']}. Has the Terraform component been applied?"
    )


def live_deploy(rule):
    # ActionParameter3 is /deploys/<id>/.
    return rule["ActionParameter3"].strip("/").split("/")[-1]


def live(args):
    print(live_deploy(live_rule(site())))


def publish(args):
    s = site()
    storage = Storage(s) if "BUNNY_STORAGE_PASSWORD" in os.environ else None
    if storage and args.deploy_id != NO_DEPLOY:
        status, _ = storage.request("GET", f"{UPLOADED}/{args.deploy_id}")
        if status != 200:
            sys.exit(
                f"Deploy {args.deploy_id} is not uploaded, or its upload did not finish."
            )
    rule = live_rule(s)
    before = live_deploy(rule)
    rule["ActionParameter3"] = f"/{DEPLOYS}/{args.deploy_id}/"
    for extra in rule.get("ExtraActions") or []:
        if extra.get("ActionParameter1") == DEPLOY_HEADER:
            extra["ActionParameter2"] = args.deploy_id
    api("POST", f"/pullzone/{s['pullzone_id']}/edgerules/addOrUpdate", rule)
    api("POST", f"/pullzone/{s['pullzone_id']}/purgeCache")
    log(f"published {args.deploy_id}, replacing {before}")
    print(before)


def prune(args):
    s = site()
    storage = Storage(s)
    current = live_deploy(live_rule(s)) if "BUNNY_API_KEY" in os.environ else None
    if current is None:
        sys.exit("prune needs BUNNY_API_KEY, to find the live deploy and keep it.")
    deploys = sorted(
        (e for e in storage.list_dir(DEPLOYS) if e["IsDirectory"]),
        key=lambda e: e["DateCreated"],
        reverse=True,
    )
    old = [e["ObjectName"] for e in deploys[args.keep :] if e["ObjectName"] != current]
    for name in old:
        for path in (f"{UPLOADED}/{name}", f"{DEPLOYS}/{name}/"):
            status, data = storage.request("DELETE", path)
            if status not in (200, 404):
                sys.exit(f"DELETE {path}: HTTP {status} {data[:200]!r}")
        log(f"deleted deploy {name}")
    log(f"kept {len(deploys) - len(old)} deploys")


def deploy_script(args):
    s = site()
    with open(args.bundle) as fh:
        code = fh.read()
    current = api("GET", f"/compute/script/{s['script_id']}/code")
    if current.get("Code") == code:
        log("the script already runs this code")
        return
    api("POST", f"/compute/script/{s['script_id']}/code", {"Code": code})
    api("POST", f"/compute/script/{s['script_id']}/publish", {"Note": args.note})
    log(f"published the script's new code ({len(code)} bytes)")


def main():
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    sub = p.add_subparsers(required=True)

    c = sub.add_parser("upload")
    c.add_argument("site_dir")
    c.set_defaults(func=upload)

    c = sub.add_parser("publish")
    c.add_argument("deploy_id")
    c.set_defaults(func=publish)

    c = sub.add_parser("live")
    c.set_defaults(func=live)

    c = sub.add_parser("prune")
    c.add_argument("--keep", type=int, required=True)
    c.set_defaults(func=prune)

    c = sub.add_parser("deploy-script")
    c.add_argument("bundle")
    c.add_argument("--note", default="")
    c.set_defaults(func=deploy_script)

    a = p.parse_args()
    a.func(a)


if __name__ == "__main__":
    main()
