#!/usr/bin/env python3
"""Move the container images that the Kix library pins to their newest version.

Usage: library_images.py

The library runs three images itself: Python and curl for `kix.healthCheck`,
and kubectl for `kix.webhookCheck`. PINS holds their repositories, tags, and
digests, and the library reads that file. For each image, the script asks the
registry for the newest version that FOLLOW allows. When it finds one, it
writes the tag and the digest to PINS and one change record for all of them to
RECORD. When nothing is newer, it writes nothing.

`bump-library-images.yml` runs it once a week, because each change makes every
health check and webhook check of a user run again.

It needs crane on PATH, and runs in the root of the repository. It fails when
a registry does not answer.
"""

import json
import re
import sys
from pathlib import Path

import readiness

PINS = Path("kix/lib/vocab/images/pins.json")
# A release moves this file into its own folder. Until then, the next move
# replaces it, so a release never lists two versions of one image.
RECORD = Path("changes/library-images.md")
# The tags each image may move to, with the version in the group. Python stays
# on its minor version, because the next one can remove modules that a
# package's check script imports.
FOLLOW = {
    "python": r"^(3\.13\.\d+)-slim$",
    "curl": r"^(\d+\.\d+\.\d+)$",
    "kubectl": r"^v(\d+\.\d+\.\d+)$",
}


def version(tag, pattern):
    """Return the version in `tag` as numbers, or None when it is not allowed."""
    m = re.match(pattern, tag)
    return tuple(int(n) for n in m[1].split(".")) if m else None


def newer_tags(tags, pinned, pattern):
    """Return the allowed tags with a newer version than `pinned`, newest first."""
    now = version(pinned, pattern)
    if now is None:
        raise ValueError(f"the pinned tag {pinned} does not match {pattern}")
    found = [(v, t) for t in tags if (v := version(t, pattern)) and v > now]
    return [t for _, t in sorted(found, reverse=True)]


def ask(*args):
    got = readiness.crane(*args)
    if got.returncode != 0:
        raise readiness.CouldNotCheck(got.stderr.strip()[-300:])
    return got.stdout.split()


def moved(pin, pattern):
    """Return `pin` at the newest version with a build for each platform it has now."""
    repository = pin["repository"]
    tags = newer_tags(ask("ls", repository), pin["tag"], pattern)
    need = readiness.needed(f"{repository}@{pin['digest']}") if tags else set()
    for tag in tags:
        if why := readiness.problem(f"{repository}:{tag}", need):
            print(f"{repository}:{tag}: {why}")
            continue
        (digest,) = ask("digest", f"{repository}:{tag}")
        print(f"{repository}: {pin['tag']} to {tag}")
        return pin | {"tag": tag, "digest": digest}
    return pin


def record(pins):
    """Return the change record for a move to `pins`."""
    refs = {name: f"`{p['repository']}:{p['tag']}`" for name, p in pins.items()}
    return f"""+++
kind = "note"
library = ["kix.healthCheck", "kix.webhookCheck"]
+++
Health checks now use the images {refs["python"]} and {refs["curl"]}, and webhook checks use {refs["kubectl"]}. The first deploy after the upgrade runs each of these checks once more, and restarts the pods of packages that use the same Python image, such as `experimental/loki` when it stores logs in a bucket. If you mirror images, add these to your registry.
"""


def main():
    pins = json.loads(PINS.read_text())
    new = {name: moved(pin, FOLLOW[name]) for name, pin in pins.items()}
    if new == pins:
        print("every image is at its newest version")
        return 0
    PINS.write_text(json.dumps(new, indent=2) + "\n")
    RECORD.write_text(record(new))
    return 0


if __name__ == "__main__":
    sys.exit(main())
