#!/usr/bin/env python3
"""Decide which updates a judge reads, and whether its verdict counts.

Usage: judge.py why <pinned> <target> <base> <report> <images> <package-dir>...
       judge.py named <git-url> <tag> <images>
       judge.py limit <name>
       judge.py check <folder> <name> <pinned> <target> <base> <package-dir>...

The judge is an agent that did not make the update. It tests the update
itself, on a machine of its own, and writes a verdict. It cannot merge
anything. These commands run outside the agents.

`why` prints a JSON list of the reasons to ask the judge, which is empty for
a routine update. <report> is the report of the agent that made the update.

`named` looks for each image in upstream's files at the released tag.
The agents read text that anyone can write, so an image from a new place
counts only when upstream's own release names it. The exit status is 1 when
one is missing.

Both read <images>, a file with the images from a new place that
`readiness.py --sources` wrote.

`check` reads `verdict.json` in <folder>, and the records of the judge's
test cluster in `activations.json`. It prints the verdict that counts as JSON:
a verdict of "good" becomes "repair" when the records do not show the old
version first and the new one after it, or when a change record says that
stored data changes and the package has no data version.

`limit` prints what a kind cluster cannot test of this package: the
`kind-limit` of its entry in sources.toml. Kix records no commit for a deploy
that does not finish, so `check` asks for no records of such a package. It
names the missing proof in `not_tested`. When the package also stores data,
only a patch release can be good.
"""

import importlib.util
import json
import re
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

import detect

# `stores_data` is in that script and not in a module of its own, because the
# workflow also reads the script from the base commit and runs it alone.
SPEC = importlib.util.spec_from_file_location(
    "upgrade_package", Path(__file__).parents[2] / "scripts/upgrade-package.py"
)
upgrade_package = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(upgrade_package)

VERDICTS = ["good", "repair", "keep"]


def git(*args):
    done = subprocess.run(["git", *args], check=True, capture_output=True, text=True)
    return done.stdout


def records(base):
    """Return the headers of the change records that the update adds."""
    names = git("diff", "--name-only", "--diff-filter=A", base, "HEAD", "changes/")
    return [
        tomllib.loads(Path(n).read_text().split("+++")[1]) for n in names.splitlines()
    ]


def why(pinned, target, report, moved, headers, data):
    """Return the reasons to ask the judge."""
    out = []
    if detect.key(pinned)[0] != detect.key(target)[0]:
        out.append("the update crosses a major version")
    if data or any(h.get("touches-data") for h in headers):
        out.append("the package stores data")
    if not re.search(r"^Risk: *routine", report, re.M | re.I):
        out.append("the agent that made the update calls it risky")
    if moved:
        out.append("an image comes from a new place")
    return out


def spellings(repository):
    """Return the ways upstream's files can name an image repository."""
    names = [repository]
    if repository.startswith("docker.io/"):
        names.append(repository.removeprefix("docker.io/").removeprefix("library/"))
    return names


def not_named(folder, images):
    """Return the images that no file of a checkout names."""

    def found(name):
        # The end of the name must be the end of the repository, so that
        # `example/app` does not match `example/app-evil`.
        pattern = (
            rf"(^|[^A-Za-z0-9._/-]|docker\.io/){re.escape(name)}($|[^A-Za-z0-9._/-])"
        )
        command = ["git", "-C", folder, "grep", "-qIE", pattern]
        return subprocess.run(command).returncode == 0

    return [i for i in images if not any(found(n) for n in spellings(i))]


def deployed_in_order(activations, base, head):
    """Say whether the base commit was deployed first and the update later.

    Kix writes an Activation for each deploy, with the commit it came from.
    Only the test cluster's own files may differ from the base commit, so
    the first deploy may have uncommitted changes and the update may not.
    """
    old, new = [], []
    for a in activations:
        status = a.get("status") or {}
        receipt = status.get("receipt") or {}
        source = receipt.get("source") or {}
        if status.get("phase") not in {"Active", "Superseded"}:
            continue
        if source.get("gitCommit") == base:
            old.append(receipt["deployedAt"])
        elif source.get("gitCommit") == head and not source.get("dirty"):
            new.append(receipt["deployedAt"])
    return bool(old and new) and min(old) < max(new)


def limit(name):
    """Return the `kind-limit` of an update's entry, or None."""
    text = (Path(__file__).parent / "sources.toml").read_text()
    return tomllib.loads(text).get(name, {}).get("kind-limit")


def judged(
    verdict, evidence, headers, stored=False, versioned=False, limit=None, step="patch"
):
    """Return the verdict that counts, as a dict with the judge's findings."""
    if not isinstance(verdict, dict) or verdict.get("verdict") not in VERDICTS:
        verdict = {
            "verdict": "repair",
            "findings": ["The judge gave no verdict that can be read."],
        }
    out = {
        "verdict": verdict["verdict"],
        "tested": texts(verdict.get("tested")),
        "not_tested": texts(verdict.get("not_tested")),
        "findings": texts(verdict.get("findings")),
    }
    if out["verdict"] == "good" and not evidence and limit:
        if stored and step != "patch":
            out["verdict"] = "keep"
            out["findings"].append(
                f"The package stores data, and kind cannot test it: {limit}. "
                "Without that test, only a patch release can be taken."
            )
        else:
            out["not_tested"].append(
                f"The upgrade as a whole, because of what kind cannot run: {limit}."
            )
    missing = []
    if not evidence and not limit:
        missing.append(
            "The records of the judge's test cluster do not show a deploy of the "
            "old version and, after it, a deploy of the new version."
        )
    if any(h.get("touches-data") for h in headers) and not versioned:
        missing.append(
            "A change record sets `touches-data`, but no package folder of the "
            "update sets a `dataVersion`."
        )
    if out["verdict"] == "good" and missing:
        out["verdict"] = "repair"
        out["findings"] += missing
    return out


def texts(value):
    return [str(v)[:2000] for v in value][:50] if isinstance(value, list) else []


def read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def main():
    command, args = sys.argv[1:2], sys.argv[2:]
    if command == ["why"] and len(args) > 5:
        pinned, target, base, report, images, *dirs = args
        text = Path(report).read_text(errors="replace")
        headers = records(base)
        found = why(
            pinned,
            target,
            text,
            read_json(images),
            headers,
            upgrade_package.stores_data(dirs, base),
        )
        print(json.dumps(found))
        return 0
    if command == ["named"] and len(args) == 3:
        url, tag, images = args
        with tempfile.TemporaryDirectory() as folder:
            git("clone", "-q", "--depth", "1", "--branch", tag, "--", url, folder)
            moved = [i["repository"] for i in read_json(images)]
            missing = not_named(folder, moved)
        for image in missing:
            print(f"::error::upstream's files at {tag} do not name the image {image}")
        return 1 if missing else 0
    if command == ["limit"] and len(args) == 1:
        print(limit(args[0]) or "")
        return 0
    if command == ["check"] and len(args) > 5:
        folder, name, pinned, target, base, *dirs = args
        activations = (read_json(f"{folder}/activations.json") or {}).get("items", [])
        head = git("rev-parse", "HEAD").strip()
        evidence = deployed_in_order(activations, base, head)
        verdict = read_json(f"{folder}/verdict.json")
        result = judged(
            verdict,
            evidence,
            records(base),
            stored=upgrade_package.stores_data(dirs, base),
            versioned=upgrade_package.has_data_version(dirs),
            limit=limit(name),
            step=detect.step(pinned, target),
        )
        print(json.dumps(result))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
