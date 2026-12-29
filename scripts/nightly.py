#!/usr/bin/env python3
"""Decide whether to publish a nightly build of Kix, and give a commit its version.

    nightly.py decide --stamp YYYYMMDDHHMM [--once-a-day]
    nightly.py set-version VERSION

`decide` reads the checkout, its tags, and the nightly builds still running,
and prints a JSON object: `{"version": ..., "release": ...}` when a nightly
should be published, or `{"skip": "<reason>"}` when not.
`.github/workflows/nightly.yml` runs it on main after the day's package updates,
at a fixed time of the day, and when someone starts that workflow by hand. With
`--once-a-day`, which the run at the fixed time uses, it also skips a day that
already has a nightly.

`set-version` writes VERSION into `cli/Cargo.toml` and into the entries for
Kix's own crates in `cli/Cargo.lock` and `cli/fuzz/Cargo.lock`. The Kix
library reports the version in `cli/Cargo.toml`, and Kix compares it with the
tag a project pins, so the tagged commit must hold the nightly's version.

A nightly is a prerelease of the next release, `X.Y.Z-nightly.YYYYMMDDHHMM`,
stamped with the UTC time it was decided, so builds started by hand on the
same day get their own versions. While a release candidate is the current
version, it is `X.Y.Z-rc.N.nightly.YYYYMMDDHHMM`, which semver puts after
`rc.N` and before `rc.N+1` and `X.Y.Z`. The time is one identifier, because
semver refuses a numeric identifier with a leading zero, such as `0830`.
"""

from __future__ import annotations

import argparse
import datetime
import json
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

VERSION = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)
# Matches nightlies of the earlier form `nightly.YYYYMMDD.HHMM` too, so the
# ones published that way stay out of the release list.
NIGHTLY = re.compile(r"[-.]nightly\.\d")
STAMP = re.compile(r"^\d{12}$")


def is_nightly(version: str) -> bool:
    return NIGHTLY.search(version) is not None


def _identifier_key(part: str):
    return (0, int(part), "") if part.isdigit() else (1, 0, part)


def version_key(version: str):
    """Return a key that sorts versions the way semver orders them."""
    match = VERSION.match(version)
    if not match:
        raise ValueError(f"{version!r} is not a version")
    core = tuple(int(n) for n in match.groups()[:3])
    pre = match.group(4)
    if pre is None:
        return core, (1,)
    return core, (0, tuple(_identifier_key(p) for p in pre.split(".")))


def release_of(version: str) -> str:
    """Return the release a version leads to: `0.14.0` for `0.14.0-rc.1`."""
    return version.split("-", 1)[0]


def next_version(
    cargo: str, tags: set[str], bump: str, stamp: str
) -> tuple[str | None, str]:
    """Return the nightly version for `stamp` and the release it leads to, or
    None and the reason there is none.

    `cargo` is the workspace version in `cli/Cargo.toml`, `tags` the
    versions with a `v<version>` tag, and `bump` what
    `change-records.py bump` prints for the unreleased records.
    """
    if not STAMP.match(stamp):
        raise ValueError(f"{stamp!r} is not a UTC time written YYYYMMDDHHMM")
    if cargo not in tags:
        return None, (
            f"cli/Cargo.toml names Kix {cargo}, which has no tag v{cargo} yet. "
            "A release is being published, so there is no nightly until it is out."
        )
    if "-" in cargo:
        version = f"{cargo}.nightly.{stamp}"
    elif bump == "none":
        return None, (
            "changes/ holds no unreleased change records, so main has nothing "
            f"that Kix {cargo} does not already have."
        )
    else:
        major, minor, patch = (int(n) for n in cargo.split("."))
        if bump == "minor":
            core = f"{major}.{minor + 1}.0"
        elif bump == "patch":
            core = f"{major}.{minor}.{patch + 1}"
        else:
            raise ValueError(f"change-records.py bump printed {bump!r}")
        version = f"{core}-nightly.{stamp}"
    if version in tags:
        return None, f"Nightly {version} is already published."
    return version, release_of(version)


def last_nightly(tags: set[str]) -> str | None:
    """Return the newest nightly among `tags`, or None."""
    nightlies = [t for t in tags if is_nightly(t) and VERSION.match(t)]
    return max(nightlies, key=version_key) if nightlies else None


def day_of(version: str) -> str:
    """Return the day a nightly was decided on, as YYYYMMDD."""
    return re.search(r"[-.]nightly\.(\d{8})", version).group(1)


def _run(*args: str, cwd: Path = ROOT) -> str:
    return subprocess.run(
        args, cwd=cwd, check=True, capture_output=True, text=True
    ).stdout


def _tags() -> set[str]:
    return {
        t[1:]
        for t in _run("git", "tag", "-l", "v[0-9]*").split()
        if VERSION.match(t[1:])
    }


def _cargo_version(root: Path = ROOT) -> str:
    with open(root / "cli" / "Cargo.toml", "rb") as f:
        return tomllib.load(f)["workspace"]["package"]["version"]


def decide(stamp: str, once_a_day: bool = False) -> dict:
    head = _run("git", "rev-parse", "HEAD").strip()
    tags = _tags()

    # Every nightly is committed to the one branch `nightly`, so a new one
    # would move that branch under a build that is still running. GitHub can
    # lose a run and keep it "queued" for ever, and no build takes 12 hours.
    now = datetime.datetime.strptime(stamp, "%Y%m%d%H%M")
    since = now - datetime.timedelta(hours=12)
    building = json.loads(
        _run(
            "gh",
            "run",
            "list",
            "--workflow",
            "cli-tests.yml",
            "--branch",
            "nightly",
            "--limit",
            "20",
            "--created",
            f">={since:%Y-%m-%dT%H:%M}:00Z",
            "--json",
            "status,url",
        )
    )
    running = [r["url"] for r in building if r.get("status") != "completed"]
    if running:
        return {"skip": f"The last nightly is still being built ({' '.join(running)})."}

    last = last_nightly(tags)
    if once_a_day and last and day_of(last) == stamp[:8]:
        return {"skip": f"Nightly {last} already went out today."}
    if last and _run("git", "rev-parse", f"v{last}^{{commit}}^").strip() == head:
        return {
            "skip": f"Main is still at {head[:12]}, which nightly {last} was built from."
        }

    records = sys.executable, str(ROOT / "scripts" / "change-records.py")
    bump = _run(*records, "bump").strip()
    version, release = next_version(_cargo_version(), tags, bump, stamp)
    if version is None:
        return {"skip": release}

    return {"version": version, "release": release, "main": head}


def _set_lock_versions(text: str, old: str, new: str) -> str:
    """Set `new` on every entry in a Cargo.lock that is a crate of this
    workspace (it has no `source`) and has version `old`."""
    blocks = text.split("\n[[package]]\n")
    for i, block in enumerate(blocks):
        if i == 0 or re.search(r"^source = ", block, re.M):
            continue
        blocks[i] = re.sub(
            rf'^version = "{re.escape(old)}"$',
            f'version = "{new}"',
            block,
            count=1,
            flags=re.M,
        )
    return "\n[[package]]\n".join(blocks)


def set_version(version: str, root: Path = ROOT) -> None:
    if not VERSION.match(version):
        raise ValueError(f"{version!r} is not a version")
    old = _cargo_version(root)
    cargo = root / "cli" / "Cargo.toml"
    text = cargo.read_text()
    section = re.search(r"^\[workspace\.package\]\n(?:(?!\[).*\n)*", text, re.M)
    if not section:
        raise ValueError("cli/Cargo.toml has no [workspace.package] table")
    body = re.sub(
        r'^version = ".*"$',
        f'version = "{version}"',
        section.group(0),
        count=1,
        flags=re.M,
    )
    cargo.write_text(text[: section.start()] + body + text[section.end() :])
    if _cargo_version(root) != version:
        raise ValueError("could not set the version in cli/Cargo.toml")
    for lock in (root / "cli" / "Cargo.lock", root / "cli" / "fuzz" / "Cargo.lock"):
        if lock.exists():
            lock.write_text(_set_lock_versions(lock.read_text(), old, version))


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    d = sub.add_parser(
        "decide", help="print the nightly version to publish, or why there is none"
    )
    d.add_argument(
        "--stamp", required=True, help="the UTC time of the build, YYYYMMDDHHMM"
    )
    d.add_argument(
        "--once-a-day",
        action="store_true",
        help="publish nothing when a nightly already went out on the day of the stamp",
    )
    s = sub.add_parser(
        "set-version", help="write a version into cli/Cargo.toml and the lockfiles"
    )
    s.add_argument("version")
    args = parser.parse_args(argv)

    if args.command == "decide":
        print(json.dumps(decide(args.stamp, args.once_a_day)))
    else:
        set_version(args.version)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
