#!/usr/bin/env python3
"""List what the second agent changed beyond text.

Usage: second_review.py <base> <first-agent's-last-commit> <package-dir>...

The second agent of an update corrects what the update tells users. Nobody
reads its commits after it, so they may change only text:

- a change record that the first agent wrote, except its kind. They may add
  that the update touches data, but not take it away.
- comments in the Nix files of the package

It prints a JSON list of all other files that differ between the first
agent's last commit and HEAD. The workflow runs the copy of this script from
the base commit, on a machine that no agent used.
"""

import json
import subprocess
import sys
import tomllib


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True).stdout


def changed(old, new):
    names = git("diff", "--name-only", "--no-renames", "-z", old, new).decode()
    return names.split("\0")[:-1]


def modified(old, new):
    names = git(
        "diff", "--name-only", "--no-renames", "--diff-filter=M", "-z", old, new
    )
    return set(names.decode().split("\0")[:-1])


def record_header(text):
    return tomllib.loads(text.decode().split("+++")[1])


def same_record(old, new):
    old, new = record_header(old), record_header(new)
    if old.get("touches-data") and not new.get("touches-data"):
        return False
    return old.get("kind") == new.get("kind")


def nix_code(text):
    """Return the parsed form of a Nix file, which has no comments."""
    command = ["nix-instantiate", "--parse", "-"]
    return subprocess.run(command, input=text, check=True, capture_output=True).stdout


def same_code(old, new):
    return nix_code(old) == nix_code(new)


def text_only(path, old, new, dirs, records):
    """Say whether the change to a file is one the second agent may make."""
    if path in records:
        same = same_record
    elif path.endswith(".nix") and any(path.startswith(f"{d}/") for d in dirs):
        same = same_code
    else:
        return False
    try:
        return same(git("show", f"{old}:{path}"), git("show", f"{new}:{path}"))
    except (IndexError, ValueError, subprocess.CalledProcessError):
        return False


def beyond_text(base, first, dirs, head="HEAD"):
    records = {p for p in changed(base, first) if p.startswith("changes/")}
    in_place = modified(first, head)
    return [
        path
        for path in changed(first, head)
        if path not in in_place or not text_only(path, first, head, dirs, records)
    ]


def main():
    if len(sys.argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    base, first, *dirs = sys.argv[1:]
    print(json.dumps(beyond_text(base, first, [d.rstrip("/") for d in dirs])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
