#!/usr/bin/env python3
"""Move kubectl, sops, and Helm in the Kix runtime to their newest version.

Usage: runtime_programs.py

kubectl moves to the newest release, because Kix applies nothing with it. sops
stays on its major version, because it decrypts every secret of a deploy. Each
major version of Helm that Kix ships stays on its minor version, because a new
one can change what charts render. A person or an agent has to try the versions
that this leaves out. `chain.py` names them in its issue (`left_out`).

The script takes each hash from the checksum file that the project publishes
beside its release. It writes the versions to PROGRAMS, RELEASES, and HELM,
and one change record for all of them to RECORD. When nothing is newer, it
writes nothing. `bump-weekly.yml` runs it once a week.

It needs GH_TOKEN, and runs in the root of the repository. It fails when an
upstream does not answer.
"""

import base64
import hashlib
import json
import os
import re
import sys
import urllib.request
from pathlib import Path

from library_images import newer_tags, version

PROGRAMS = Path("cli/kix-core/runtime/programs.json")
RELEASES = Path("cli/runtime/releases.json")
HELM = Path("kix/lib/helm-versions.json")
# A release moves this file into its own folder. Until then, the next move
# replaces it.
RECORD = Path("changes/runtime-programs.md")
TAG = r"^v(\d+\.\d+\.\d+)$"
# The Go names of the platforms, as each project writes them in its file names.
PLATFORMS = {
    "x86_64-linux": "linux-amd64",
    "aarch64-linux": "linux-arm64",
    "x86_64-darwin": "darwin-amd64",
    "aarch64-darwin": "darwin-arm64",
}


def get(url):
    headers = {}
    if url.startswith("https://api.github.com/"):
        headers["Authorization"] = f"Bearer {os.environ['GH_TOKEN']}"
    with urllib.request.urlopen(
        urllib.request.Request(url, headers=headers), timeout=60
    ) as r:
        return r.read()


def tags(repository):
    """Return the tags of the newest releases of a GitHub repository."""
    url = f"https://api.github.com/repos/{repository}/releases?per_page=100"
    return [
        r["tag_name"]
        for r in json.loads(get(url))
        if not r["draft"] and not r["prerelease"]
    ]


def newest(found, pinned, pattern=TAG):
    """Return the newest version in the tags `found`, or `pinned`."""
    newer = newer_tags(found, f"v{pinned}", pattern)
    return newer[0].removeprefix("v") if newer else pinned


def same(numbers, pinned):
    """Return the pattern for the releases that share the first `numbers` of `pinned`."""
    kept = ".".join(pinned.split(".")[:numbers])
    return rf"^v({re.escape(kept)}(?:\.\d+){{{3 - numbers}}})$"


def left_out(found, shipped, numbers):
    """Return the newest version for each major version that `same` leaves out.

    `found` is the list of release tags, and `shipped` the versions Kix ships.
    """
    shipped = {version(f"v{v}", TAG) for v in shipped}
    newest_of = {}
    for v in (version(t, TAG) for t in found):
        if v and v > max((s for s in shipped if s[0] <= v[0]), default=v):
            newest_of[v[0]] = max(v, newest_of.get(v[0], v))
    pinned = {s[:numbers] for s in shipped}
    return [
        ".".join(map(str, v))
        for v in sorted(newest_of.values())
        if v[:numbers] not in pinned
    ]


def sha256(text):
    """Return the hash at the start of a checksum file, in hexadecimal."""
    word = text.decode().split()[0]
    if not re.fullmatch(r"[0-9a-f]{64}", word):
        raise ValueError(f"not a SHA-256: {word[:80]}")
    return word


def sri(digest):
    return "sha256-" + base64.b64encode(bytes.fromhex(digest)).decode()


def licence(repository, v):
    url = f"https://raw.githubusercontent.com/{repository}/v{v}/LICENSE"
    return sri(hashlib.sha256(get(url)).hexdigest())


def kubectl(v, platforms):
    def one(p):
        path = PLATFORMS[p].replace("-", "/")
        return sri(
            sha256(get(f"https://dl.k8s.io/release/v{v}/bin/{path}/kubectl.sha256"))
        )

    return {
        "version": v,
        "hashes": {p: one(p) for p in platforms},
        "licenceHash": licence("kubernetes/kubernetes", v),
    }


def sops(v, platforms):
    base = f"https://github.com/getsops/sops/releases/download/v{v}/sops-v{v}"
    sums = {}
    for line in get(f"{base}.checksums.txt").splitlines():
        digest, name = line.split()
        sums[name.decode()] = sha256(digest)
    return {
        "version": v,
        "hashes": {
            p: sri(sums[f"sops-v{v}.{PLATFORMS[p].replace('-', '.')}"])
            for p in platforms
        },
        "licenceHash": licence("getsops/sops", v),
    }


def helm_release(v, platforms):
    url = "https://get.helm.sh/helm-v{}-{}.tar.gz.sha256sum"
    return {
        "version": v,
        "sha256": {p: sha256(get(url.format(v, PLATFORMS[p]))) for p in platforms},
    }


def record(helm, releases):
    """Return the change record for a move to these versions."""
    helms = " and ".join(
        helm[m]["version"] for m in sorted(helm, key=int, reverse=True)
    )
    return f"""+++
kind = "changed"
+++
The Kix runtime now ships Helm {helms}, kubectl {releases["kubectl"]["version"]}, and sops {releases["sops"]["version"]}.
"""


def write(path, content):
    path.write_text(json.dumps(content, indent=2) + "\n")


def main():
    helm = json.loads(HELM.read_text())
    releases = json.loads(RELEASES.read_text())
    before = json.dumps([helm, releases])

    for name, repository, make, pattern in (
        ("kubectl", "kubernetes/kubernetes", kubectl, TAG),
        ("sops", "getsops/sops", sops, same(1, releases["sops"]["version"])),
    ):
        pinned = releases[name]
        v = newest(tags(repository), pinned["version"], pattern)
        if v != pinned["version"]:
            print(f"{name}: {pinned['version']} to {v}")
            releases[name] = make(v, pinned["hashes"])
    found = tags("helm/helm")
    for major, pinned in helm.items():
        v = newest(found, pinned["version"], same(2, pinned["version"]))
        if v != pinned["version"]:
            print(f"helm: {pinned['version']} to {v}")
            helm[major] = helm_release(v, pinned["sha256"])

    if json.dumps([helm, releases]) == before:
        print("every program is at its newest version")
        return 0
    write(HELM, helm)
    write(RELEASES, releases)
    programs = json.loads(PROGRAMS.read_text())
    programs["helm"] = [helm[m]["version"] for m in sorted(helm, key=int)]
    for name in releases:
        programs[name] = [releases[name]["version"]]
    # One line for each program, as the file is written by hand.
    lines = ",\n".join(f'  "{n}": {json.dumps(v)}' for n, v in programs.items())
    PROGRAMS.write_text(f"{{\n{lines}\n}}\n")
    RECORD.write_text(record(helm, releases))
    return 0


if __name__ == "__main__":
    sys.exit(main())
