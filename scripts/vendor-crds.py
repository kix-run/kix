#!/usr/bin/env python3
"""Vendor upstream CRDs, operator RBAC, and cloud IAM policies into the kix
packages that ship them.

Every package that owns CRDs keeps them under `<pkg>/crds/`, one JSON file
per CRD named `<metadata.name>.json`, next to a `sources.txt` listing the
public URLs they come from (one per line, optionally followed by the CRD
names to take from that document). A package whose upstream is not a public
URL ships `crds/update.py` instead, exposing `crds() -> list[dict]` and
saying in a comment why the URL list did not fit.

A package that grants an operator upstream's own roles keeps them under
`<pkg>/rbac/`, one JSON file per ClusterRole or Role named
`<kind>-<name>.json`, from a `sources.txt` whose every URL names the roles
to take as `Kind/name`.

A package whose software calls a cloud API keeps the IAM policies upstream
publishes for it under `<pkg>/iam/`, one JSON file per policy. A
`sources.txt` lists the URLs of plain JSON documents, each written under its
own file name. When upstream publishes them another way, `iam/update.py`
exposes `policies() -> dict[str, dict]`, file name to document.

    uv run scripts/vendor-crds.py                # refresh every package
    uv run scripts/vendor-crds.py velero arc     # just these
    uv run scripts/vendor-crds.py --check        # fail if anything drifted

`--check` runs in CI on every pull request that touches a package. The
script is deliberately dumb: fetch, keep the CustomResourceDefinition
documents, sort, write. Anything project-specific belongs in that package's
`sources.txt`. Design: discussions/146_crd_vendoring_and_upgrades.md.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import importlib.util
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from vendor_crds import (
    VendorError,
    fetch,
    fetch_crds,
    file_name,
    parse_sources,
    policy_in,
    render,
    roles_in,
)

REPO = pathlib.Path(__file__).resolve().parent.parent
# Packages sit one level down, in `stable/` or `experimental/`.
PACKAGES = REPO / "kix" / "packages"


def discover(names: list[str]) -> list[pathlib.Path]:
    """The `crds/`, `rbac/`, and `iam/` directories to process, all of them
    or the named packages'. `rbac/` may not use an `update.py` in place of
    a `sources.txt`."""
    dirs = sorted(
        d
        for kind in ("crds", "rbac", "iam")
        for d in PACKAGES.glob(f"*/*/{kind}")
        if (d / "sources.txt").exists()
        or (d.name != "rbac" and (d / "update.py").exists())
    )
    if names:
        dirs = [d for d in dirs if d.parent.name in names]
        if missing := sorted(set(names) - {d.parent.name for d in dirs}):
            sys.exit(f"no crds/, rbac/, or iam/ sources in: {', '.join(missing)}")
    return dirs


def load(script: pathlib.Path):
    """Import a package's `update.py`."""
    directory = script.parent
    spec = importlib.util.spec_from_file_location(
        f"{directory.name}_{directory.parent.name}", script
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)  # type: ignore[union-attr]
    return module


def wanted(directory: pathlib.Path) -> dict[str, str]:
    """`file name -> rendered content` for one directory, from its sources."""
    script = directory / "update.py"
    if directory.name == "iam":
        if script.exists():
            policies = load(script).policies()
        else:
            sources = parse_sources(directory / "sources.txt")
            if named := [url for url, names in sources if names]:
                raise VendorError(
                    f"iam/ takes whole files, so remove the names after {named[0]}"
                )
            policies = {
                url.rsplit("/", 1)[-1]: policy_in(fetch(url), source=url)
                for url, _ in sources
            }
        return {name: render(policy) for name, policy in policies.items()}
    if directory.name == "rbac":
        objects = [
            role
            for url, selectors in parse_sources(directory / "sources.txt")
            for role in roles_in(fetch(url), selectors, source=url)
        ]
    elif script.exists():
        objects = load(script).crds()
    else:
        objects = [
            crd
            for url, only in parse_sources(directory / "sources.txt")
            for crd in fetch_crds(url, only)
        ]
    out: dict[str, str] = {}
    for obj in objects:
        name = file_name(obj)
        if name in out:
            raise VendorError(f"{obj['metadata']['name']} is produced twice")
        out[name] = render(obj)
    return out


def reconcile(directory: pathlib.Path, files: dict[str, str], check: bool) -> list[str]:
    """Write (or, in check mode, compare) one package's files. Returns the
    lines to print; a line starting with a capital is a problem."""
    lines: list[str] = []
    rel = directory.relative_to(REPO)
    for name, content in sorted(files.items()):
        target = directory / name
        if target.exists() and target.read_text() == content:
            lines.append(f"  ok       {rel / name}")
        elif check:
            lines.append(f"  STALE    {rel / name}")
        else:
            target.write_text(content)
            lines.append(f"  written  {rel / name}")
    for stray in sorted(directory.glob("*.json")):
        if stray.name in files:
            continue
        if check:
            lines.append(f"  ORPHAN   {rel / stray.name} (no source produces it)")
        else:
            stray.unlink()
            lines.append(f"  removed  {rel / stray.name}")
    return lines


def process(directory: pathlib.Path, check: bool) -> tuple[str, list[str], bool]:
    package = directory.parent.name
    if directory.name != "crds":
        package = f"{package}/{directory.name}"
    try:
        lines = reconcile(directory, wanted(directory), check)
    except VendorError as error:
        return package, [f"  ERROR    {error}"], False
    return (
        package,
        lines,
        not any(line.lstrip().startswith(("STALE", "ORPHAN")) for line in lines),
    )


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "packages",
        nargs="*",
        help="package names; default is every package with crds/, rbac/, or iam/",
    )
    parser.add_argument(
        "--check", action="store_true", help="exit non-zero if any file would change"
    )
    parser.add_argument(
        "-j", "--jobs", type=int, default=8, help="packages processed in parallel"
    )
    args = parser.parse_args()

    directories = discover(args.packages)
    if not directories:
        sys.exit(
            "no package under kix/packages has a sources.txt or update.py under crds/, rbac/, or iam/"
        )

    failed: list[str] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        for package, lines, ok in pool.map(
            lambda d: process(d, args.check), directories
        ):
            print(f"{package}:")
            print("\n".join(lines))
            if not ok:
                failed.append(package)

    if failed:
        verb = "do not match their sources" if args.check else "could not be vendored"
        print(
            f"\n{len(failed)} package(s) {verb}: {', '.join(failed)}", file=sys.stderr
        )
        if args.check:
            print("Run scripts/vendor-crds.py to refresh them.", file=sys.stderr)
        return 1
    print(f"\n{len(directories)} package(s) up to date.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
