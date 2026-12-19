#!/usr/bin/env python3
"""Decide whether to publish a nightly build of Kix, and give a commit its version.

    nightly.py decide --stamp YYYYMMDD.HHMM [--workflow NAME]
    nightly.py set-version VERSION

`decide` reads the checkout, its tags, and the workflow runs on its commit,
and prints a JSON object: `{"version": ..., "release": ...}` when a nightly
should be published, or `{"skip": "<reason>"}` when not.
`.github/workflows/nightly.yml` runs it once a day on main, and whenever someone
starts that workflow by hand for a build during the day.

`set-version` writes VERSION into `cli/Cargo.toml` and into the entries for
Kix's own crates in `cli/Cargo.lock` and `cli/fuzz/Cargo.lock`. The Kix
library reports the version in `cli/Cargo.toml`, and Kix compares it with the
tag a project pins, so the tagged commit must hold the nightly's version.

A nightly is a prerelease of the next release, `X.Y.Z-nightly.YYYYMMDD.HHMM`,
stamped with the UTC time it was decided, so builds started by hand on the
same day get their own versions. While a release candidate is the current
version, it is `X.Y.Z-rc.N.nightly.YYYYMMDD.HHMM`, which semver puts after
`rc.N` and before `rc.N+1` and `X.Y.Z`.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

VERSION = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)
NIGHTLY = re.compile(r"[-.]nightly\.\d{8}\.\d{4}$")
STAMP = re.compile(r"^\d{8}\.\d{4}$")

# Workflow runs on main's head whose conclusion lets a nightly go out.
PASSED = {"success", "skipped", "neutral"}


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
        raise ValueError(f"{stamp!r} is not a UTC time written YYYYMMDD.HHMM")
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


def unfinished_runs(runs: list[dict], exclude: set[str]) -> list[str]:
    """Return a line for each push run on main's head that has not passed.

    `runs` are `gh run list --json` objects. Only runs started by the push
    count: a scheduled run on the same commit, such as the daily security
    audit, checks something other than the commit. The workflows named in
    `exclude` are left out, so the nightly workflow does not wait for itself.
    """
    lines = []
    for run in runs:
        if run.get("event") != "push" or run.get("workflowName") in exclude:
            continue
        name = run.get("workflowName", "?")
        if run.get("status") != "completed":
            lines.append(f"{name} is still running ({run.get('url', '')}).")
        elif run.get("conclusion") not in PASSED:
            lines.append(
                f"{name} ended with {run.get('conclusion')} ({run.get('url', '')})."
            )
    return lines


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


def decide(stamp: str, workflow: str) -> dict:
    head = _run("git", "rev-parse", "HEAD").strip()
    tags = _tags()

    # Every nightly is committed to the one branch `nightly`, so a new one
    # would move that branch under a build that is still running.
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
            "--json",
            "status,url",
        )
    )
    running = [r["url"] for r in building if r.get("status") != "completed"]
    if running:
        return {"skip": f"The last nightly is still being built ({' '.join(running)})."}

    last = last_nightly(tags)
    if last and _run("git", "rev-parse", f"v{last}^{{commit}}^").strip() == head:
        return {
            "skip": f"Main is still at {head[:12]}, which nightly {last} was built from."
        }

    records = sys.executable, str(ROOT / "scripts" / "change-records.py")
    bump = _run(*records, "bump").strip()
    version, release = next_version(_cargo_version(), tags, bump, stamp)
    if version is None:
        return {"skip": release}

    runs = json.loads(
        _run(
            "gh",
            "run",
            "list",
            "--commit",
            head,
            "--limit",
            "100",
            "--json",
            "workflowName,event,status,conclusion,url",
        )
    )
    waiting = unfinished_runs(runs, {workflow})
    if waiting:
        return {
            "skip": f"Main's head {head[:12]} has not passed its checks. "
            + " ".join(waiting)
        }

    due = subprocess.run(
        [*records, "check", "--release", release],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    if due.returncode != 0:
        return {
            "skip": f"A change record is due for removal in {release}: {due.stdout}{due.stderr}".strip()
        }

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
        "--stamp", required=True, help="the UTC time of the build, YYYYMMDD.HHMM"
    )
    d.add_argument(
        "--workflow",
        default=os.environ.get("GITHUB_WORKFLOW", "Nightly"),
        help="the name of the workflow running this, whose own runs are not waited for",
    )
    s = sub.add_parser(
        "set-version", help="write a version into cli/Cargo.toml and the lockfiles"
    )
    s.add_argument("version")
    args = parser.parse_args(argv)

    if args.command == "decide":
        print(json.dumps(decide(args.stamp, args.workflow)))
    else:
        set_version(args.version)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
