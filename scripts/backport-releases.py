#!/usr/bin/env python3
"""Copy the releases of kix-run/kix-releases into kix-run/kix.

Releases used to be published in kix-run/kix-releases. This script makes the
same release in kix-run/kix for each of them, oldest first, on the tag that
kix-run/kix already has. Each copy has the same title, notes, prerelease flag
and assets. The assets are signed, so the script copies their bytes and never
builds or signs anything. It downloads each asset, checks its sha256 against
the digest GitHub reports for the source, uploads it, and checks the copy's
digest against the source again.

The script creates no tag. A release whose tag is missing in kix-run/kix is
listed and left out. A release that kix-run/kix already has is checked
against its source and not changed. Every copy is created without the
"Latest" mark. At the end, the newest stable release in kix-run/kix gets it.

    scripts/backport-releases.py --dry-run
    scripts/backport-releases.py --scratch /path/to/empty/dir

It needs `gh`, logged in with write access to the target repository.
"""

import argparse
import hashlib
import json
import pathlib
import re
import shutil
import subprocess
import sys

SOURCE = "kix-run/kix-releases"
TARGET = "kix-run/kix"
SEMVER = re.compile(
    r"^v(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?$"
)


# Run gh. Its stderr always goes into the error, so a failure says why.
def gh(*args, capture=True):
    result = subprocess.run(
        ["gh", *args],
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE,
        text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(
            f"gh {' '.join(args)} exited {result.returncode}: {result.stderr.strip() or '(no output)'}"
        )
    return result.stdout if capture else ""


def releases(repo):
    out = gh("api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100")
    return [r for page in json.loads(out) for r in page]


def tag_exists(repo, tag):
    result = subprocess.run(
        ["gh", "api", f"repos/{repo}/git/ref/tags/{tag}"],
        capture_output=True,
        text=True,
    )
    return result.returncode == 0


# Return a key that sorts tags as semver: a prerelease before its release,
# and build metadata (v0.1.0+375) by its number after the plain version.
def semver_key(tag):
    m = SEMVER.match(tag)
    if not m:
        return ((-1, -1, -1), (0,), (), 0)
    major, minor, patch, pre, build = m.groups()
    pre_key = (1,) if pre is None else (0,)
    pre_parts = tuple(
        (0, int(p), "") if p.isdigit() else (1, 0, p)
        for p in (pre or "").split(".")
        if p
    )
    build_key = int(build) if build and build.isdigit() else 0
    return ((int(major), int(minor), int(patch)), pre_key, pre_parts, build_key)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def digest_of(asset):
    d = asset.get("digest") or ""
    return d.removeprefix("sha256:") or None


def assets_by_name(release):
    return {a["name"]: a for a in release["assets"]}


# Return the problems with a copied release, compared with its source.
def compare(src, dst):
    problems = []
    for field in ("name", "body", "prerelease"):
        if (src.get(field) or "") != (dst.get(field) or ""):
            problems.append(f"{field} differs")
    if dst.get("draft"):
        problems.append("the copy is a draft")
    s, d = assets_by_name(src), assets_by_name(dst)
    if set(s) != set(d):
        problems.append(
            f"assets differ: missing {sorted(set(s) - set(d))}, extra {sorted(set(d) - set(s))}"
        )
    for name in sorted(set(s) & set(d)):
        if s[name]["size"] != d[name]["size"]:
            problems.append(f"{name}: size {d[name]['size']}, source {s[name]['size']}")
        elif (
            digest_of(s[name])
            and digest_of(d[name])
            and digest_of(s[name]) != digest_of(d[name])
        ):
            problems.append(
                f"{name}: sha256 {digest_of(d[name])}, source {digest_of(s[name])}"
            )
        elif not (digest_of(s[name]) and digest_of(d[name])):
            problems.append(
                f"{name}: GitHub reports no digest, so the copy cannot be checked"
            )
    return problems


def copy(src, scratch):
    tag = src["tag_name"]
    folder = scratch / tag
    folder.mkdir(parents=True, exist_ok=False)
    # One asset at a time, so a failed download names its asset.
    for name in sorted(assets_by_name(src)):
        try:
            gh(
                "release",
                "download",
                tag,
                "--repo",
                SOURCE,
                "--pattern",
                name,
                "--dir",
                str(folder),
                capture=False,
            )
        except RuntimeError as e:
            size = assets_by_name(src)[name]["size"]
            raise RuntimeError(f"downloading {name} ({size} bytes): {e}") from None
    files = []
    for name, asset in sorted(assets_by_name(src).items()):
        path = folder / name
        actual = sha256(path)
        expected = digest_of(asset)
        if expected is None:
            raise RuntimeError(
                f"{tag}/{name}: the source has no digest to check the download against"
            )
        if actual != expected:
            raise RuntimeError(
                f"{tag}/{name}: downloaded sha256 {actual}, source {expected}"
            )
        files.append(str(path))
    notes = scratch / f"{tag}.notes.md"
    notes.write_text(src.get("body") or "")
    args = [
        "release",
        "create",
        tag,
        *files,
        "--repo",
        TARGET,
        "--verify-tag",
        "--title",
        src.get("name") or tag,
        "--notes-file",
        str(notes),
        "--latest=false",
    ]
    if src["prerelease"]:
        args.append("--prerelease")
    gh(*args, capture=False)
    dst = json.loads(gh("api", f"repos/{TARGET}/releases/tags/{tag}"))
    problems = compare(src, dst)
    if not problems:
        shutil.rmtree(folder)
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="print what would be copied and copy nothing",
    )
    parser.add_argument(
        "--scratch", type=pathlib.Path, help="an empty folder for the downloads"
    )
    args = parser.parse_args()
    if not args.dry_run:
        if args.scratch is None:
            parser.error("--scratch is required unless --dry-run is given")
        args.scratch.mkdir(parents=True, exist_ok=True)
        if any(args.scratch.iterdir()):
            parser.error(f"{args.scratch} is not empty")

    source = [r for r in releases(SOURCE) if not r["draft"]]
    source.sort(key=lambda r: semver_key(r["tag_name"]))
    target = {r["tag_name"]: r for r in releases(TARGET)}

    missing, copied, present, failed = [], [], [], []
    for src in source:
        tag = src["tag_name"]
        size = sum(a["size"] for a in src["assets"])
        line = f"{tag:<16} {'prerelease' if src['prerelease'] else 'release':<10} {len(src['assets']):>2} assets {size / 1e6:>8.1f} MB"
        if tag in target:
            problems = compare(src, target[tag])
            status = "already in kix-run/kix" + (
                f", but: {'; '.join(problems)}" if problems else ", matches"
            )
            (failed if problems else present).append(tag)
            print(f"{line}  {status}")
            continue
        if not tag_exists(TARGET, tag):
            missing.append(tag)
            print(f"{line}  no tag in kix-run/kix, left out")
            continue
        if args.dry_run:
            undigested = [a["name"] for a in src["assets"] if not digest_of(a)]
            if undigested:
                failed.append(tag)
                print(
                    f"{line}  cannot copy: no source digest for {', '.join(undigested)}"
                )
                continue
            copied.append(tag)
            print(f"{line}  would copy")
            continue
        try:
            problems = copy(src, args.scratch)
        except RuntimeError as e:
            failed.append(tag)
            print(f"{line}  failed: {e}")
            print(
                "Stopping, so the releases stay in order. Fix the cause and run the script again."
            )
            break
        if problems:
            failed.append(tag)
            print(f"{line}  copied, but: {'; '.join(problems)}")
            break
        copied.append(tag)
        print(f"{line}  copied, every sha256 matches the source")

    # The newest stable release in kix-run/kix after the copy, which may be
    # one the release job published there itself.
    def stable(tag):
        m = SEMVER.match(tag)
        return m is not None and m.group(4) is None and m.group(5) is None

    if args.dry_run:
        after = [
            t for t, r in target.items() if not r["draft"] and not r["prerelease"]
        ] + copied
    else:
        after = [
            r["tag_name"]
            for r in releases(TARGET)
            if not r["draft"] and not r["prerelease"]
        ]
    candidates = [t for t in after if stable(t)]
    newest = max(candidates, key=semver_key) if candidates else None
    if newest:
        if args.dry_run:
            print(f"\nWould mark {newest} as the latest release of kix-run/kix.")
        else:
            gh("release", "edit", newest, "--repo", TARGET, "--latest", capture=False)
            print(f"\nMarked {newest} as the latest release of kix-run/kix.")

    verb = "would copy" if args.dry_run else "copied"
    print(
        f"\n{len(source)} releases in {SOURCE}: {len(copied)} {verb}, {len(present)} already present, "
        f"{len(missing)} without a tag in {TARGET}, {len(failed)} failed."
    )
    if missing:
        print("No tag in kix-run/kix, so not copied: " + " ".join(missing))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
