#!/usr/bin/env python3
"""Find packages that are behind upstream, and start a bump for each.

Usage: detect.py <packages.json> [--dispatch N]
       detect.py --pinned <name> <packages.json>

<packages.json> is the output of
`nix eval --json .#legacyPackages.<system>.kixPackages`. The script reads
`sources.toml` next to it and lists upstream's releases for each entry. The
target of a bump is the newest release whose images the registry has
(`readiness.py`), so a release that is tagged before its images are
published waits, and an older release that is published is taken
meanwhile. A release also waits until it is WAIT days old, so that upstream
can withdraw or repair it first, unless its notes name a security fix. The
script writes a summary in Markdown to stdout. With
`--dispatch N` it starts the bump workflow for at most N packages.

It skips a target that the bump workflow already handled: an issue or pull
request from the bump app names it, a run for it is still going, or TRIES
runs for it failed, or an agent decided against it. The next upstream
release is a new target and starts again at the first try. A run that
stopped because the Claude API refused to serve it, such as at the monthly
spend limit, says nothing about the package, so it does not count as a try.

Two entries can cover the same package folder, such as the release lines of
Ceph. Their bumps would change the same files, so the script starts one of
them, and the next run starts another once that bump is merged or closed.

Upstream can also build an image again under the tag that a package pins
(`rebuilt.py`). The script then starts `bump-rebuilt.yml` for the package,
which tests the new build without an agent. An update to a new version comes
first: while one is due or running for the same package folder, the new build
waits.

`--pinned` prints the version the named entry pins and does nothing else.

It needs GITHUB_TOKEN and GITHUB_REPOSITORY, and git, nix, and crane on PATH.
"""

import datetime
import http.client
import json
import os
import re
import subprocess
import sys
import tomllib
import urllib.error
import urllib.parse
import tempfile
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import readiness
import rebuilt

DEFAULT_TAGS = r"^v?(\d+(?:\.\d+)+)$"
BOT = "kix-run-bump[bot]"
WORKFLOW = "bump-agent.yml"
REBUILT = "bump-rebuilt.yml"
# The step of WORKFLOW that fails when the Claude API refused to serve the run.
REFUSED_STEP = "Stop because the Claude API refused the run"
# The step that fails when an agent decided against the version.
STAYS_STEP = "Keep the current version"
# The step of REBUILT that fails when no test can judge the new build.
UNTESTED_STEP = "Find the tests of the package"
RUNNING = {"queued", "in_progress", "waiting", "pending", "requested"}
# GitHub can lose a run: it stays "queued" without a job, and can be neither
# cancelled nor deleted. No bump runs this long.
LOST = datetime.timedelta(hours=12)
FAILED = {"failure", "timed_out", "startup_failure"}
# How often an update to one version may fail. bump-agent.yml counts the tries
# and starts the next one itself. The number is in its `retry` job too.
TRIES = 3
# How old a release must be, unless its notes name a security fix.
WAIT = datetime.timedelta(days=3)
SECURITY = re.compile(r"\bCVE-\d{4}-\d+|\bGHSA-|\bsecurity\b|\bvulnerabilit", re.I)
# The title that bump-agent.yml and bump-rebuilt.yml give a run.
TITLE = re.compile(r"^Bump (\S+) to (\S+)(?: \(try (\d)\))?$")
API = os.environ.get("GITHUB_API_URL", "https://api.github.com")
REPO = os.environ.get("GITHUB_REPOSITORY")
TOKEN = os.environ.get("GITHUB_TOKEN")

IMAGES_EXPR = """
let
  lib = (builtins.getFlake (toString ./.)).inputs.nixpkgs.lib;
in
import ./kix/packages/release-images.nix { inherit lib; }
  (builtins.fromJSON (builtins.readFile %s))
"""


def api(path, data=None):
    url = path if path.startswith("https://") else f"{API}/{path}"
    req = urllib.request.Request(
        url,
        data=None if data is None else json.dumps(data).encode(),
        method="GET" if data is None else "POST",
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Accept": "application/vnd.github+json",
        },
    )
    # GitHub answers a slow listing with 502 or 504 now and then, and a long
    # one can break off. Only a read is asked for again: a request that
    # starts a workflow may have worked although the answer was lost.
    tries = 3 if data is None else 1
    for attempt in range(1, tries + 1):
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                body = resp.read()
                return json.loads(body) if body else None
        except (OSError, http.client.HTTPException) as e:
            refused = isinstance(e, urllib.error.HTTPError) and e.code < 500
            if refused or attempt == tries:
                raise


def pages(path, limit=10, size=100):
    sep = "&" if "?" in path else "?"
    for n in range(1, limit + 1):
        got = api(f"{path}{sep}per_page={size}&page={n}")
        if isinstance(got, dict):
            got = next(v for v in got.values() if isinstance(v, list))
        yield from got
        if len(got) < size:
            return


def key(version):
    return tuple(int(x) for x in version.split("."))


def step(pinned, target):
    a, b = key(pinned), key(target)
    if b[0] != a[0] or (a[0] == 0 and b[1:2] != a[1:2]):
        return "major"
    return "minor" if b[1:2] != a[1:2] else "patch"


def releases_of(repo):
    """Return a GitHub project's releases by tag, or None when it has none."""
    m = re.match(r"^https://github\.com/([^/]+)/([^/]+?)(?:\.git)?$", repo)
    if not m:
        return None
    # A page of 100 releases with their notes can take GitHub longer than its
    # gateway allows.
    releases = list(pages(f"repos/{m[1]}/{m[2]}/releases", limit=6, size=50))
    if not releases:
        return None
    return {
        r["tag_name"]: r for r in releases if not r["draft"] and not r["prerelease"]
    }


def git_tags(repo):
    out = subprocess.run(
        ["git", "ls-remote", "--tags", "--refs", repo],
        capture_output=True,
        text=True,
        timeout=120,
        check=True,
    ).stdout
    return [line.split("refs/tags/", 1)[1] for line in out.splitlines()]


def tag_day(repo, tag):
    """Return the day on which a git tag was made, or its commit when it has no date."""
    ref = f"refs/tags/{tag}"
    with tempfile.TemporaryDirectory() as d:

        def git(*args):
            return subprocess.run(
                ["git", "-C", d, *args],
                capture_output=True,
                text=True,
                timeout=120,
                check=True,
            ).stdout.strip()

        git("init", "--quiet", "--bare")
        git("fetch", "--quiet", "--depth=1", "--filter=tree:0", repo, f"{ref}:{ref}")
        made = git("for-each-ref", "--format=%(creatordate:iso-strict)", ref)
    return datetime.datetime.fromisoformat(made).astimezone(datetime.UTC).date()


def too_new(tag, release, repo, today, tag_day=tag_day):
    """Say until when a release must wait because it is new, or return None.

    `release` is GitHub's entry for it, or None when upstream only has git
    tags. A tag has no notes, so nothing can shorten its wait.
    """
    if release is None:
        day = tag_day(repo, tag)
    elif SECURITY.search(release.get("body") or ""):
        return None
    else:
        day = datetime.datetime.fromisoformat(release["published_at"]).date()
    if today >= day + WAIT:
        return None
    return f"it came out on {day}, so it waits until {day + WAIT}"


def matching(tags, entry, pinned):
    """Return the releases among `tags` as (version, tag), newest first.

    A tag counts when the entry's pattern matches it, its version is not in
    `skip`, and it is on the line `track` names.
    """
    pattern = re.compile(entry.get("tags", DEFAULT_TAGS))
    skip = entry.get("skip", {})
    track = {"major": 1, "minor": 2}.get(entry.get("track"))
    found = []
    for tag in tags:
        m = pattern.match(tag)
        if not m:
            continue
        version = m[1].replace("_", ".")
        if version in skip or len(version.split(".")) < 2:
            continue
        if track and key(version)[:track] != key(pinned)[:track]:
            continue
        found.append((key(version), version, tag))
    return [f[1:] for f in sorted(found, reverse=True)]


def candidates(entry, pinned):
    """Return upstream's releases as (version, tag), newest first, and GitHub's entries.

    The entries are None when the releases are git tags.
    """
    pattern = re.compile(entry.get("tags", DEFAULT_TAGS))
    tags = releases = releases_of(entry["repo"])
    source = "releases"
    if not tags or not any(pattern.match(t) for t in tags):
        tags, releases, source = git_tags(entry["repo"]), None, "tags"
    found = matching(tags, entry, pinned)
    if not found:
        raise RuntimeError(f"no {source} matched {pattern.pattern}")
    return found, releases


def in_reach(newer, pinned, through):
    """Return the versions of `newer` that upstream supports moving to from `pinned`.

    With `through = "minor"`, that is the patches of the pinned minor
    version while it has any newer than `pinned`, and the patches of the
    next minor version after that.
    """
    if through is None or not newer:
        return newer
    if through != "minor":
        raise RuntimeError(f'through = "{through}" is not supported. Use "minor".')

    def line(version):
        return key(version)[:2]

    lines = {line(v) for v, _ in newer}
    wanted = line(pinned) if line(pinned) in lines else min(lines)
    return [(v, t) for v, t in newer if line(v) == wanted]


def release_images(wanted):
    """Return the images each package would pin at each version in `wanted`.

    `wanted` maps a package name to `{"from": pinned, "to": [versions]}`.
    """
    if not wanted:
        return {}
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump(wanted, f)
        f.flush()
        out = subprocess.run(
            ["nix", "eval", "--json", "--impure", "--expr", IMAGES_EXPR % f.name],
            check=True,
            capture_output=True,
            text=True,
        ).stdout
    return json.loads(out)


def pick(
    newer,
    images,
    look=readiness.problem,
    need=readiness.needed,
    wait=lambda tag: None,
):
    """Return the newest version of `newer` that is ready, and why each newer one is not.

    `images` maps a version to the images of that release, each with the
    `ref` to ask for and the reference it `replaces`. A release with no such
    image cannot be checked here, so it counts as ready. `wait` says why a
    release must wait although its images are there, or returns None. Raises
    readiness.CouldNotCheck when a registry did not answer, because an older
    release must not be taken while nothing is known about a newer one.
    """
    needs = {}
    not_ready = []
    for version, tag in newer:
        why = None
        for image in images.get(version, []):
            if image["replaces"] not in needs:
                needs[image["replaces"]] = need(image["replaces"])
            found = look(image["ref"], needs[image["replaces"]])
            if found:
                why = f"`{image['ref']}`: {found}"
                break
        why = why or wait(tag)
        if why is None:
            return (version, tag), not_ready
        not_ready.append((version, why))
    return None, not_ready


def pinned_version(name, entry, versions):
    if "pinned" in entry:
        spec = entry["pinned"]
        m = re.search(spec["match"], Path(spec["file"]).read_text())
        if not m:
            raise RuntimeError(f"{spec['match']} matches nothing in {spec['file']}")
        return m[1]
    found = {versions.get(p) for p in entry["packages"]}
    if None in found:
        missing = [p for p in entry["packages"] if versions.get(p) is None]
        raise RuntimeError(f"no meta.version for {', '.join(missing)}")
    if len(found) > 1:
        raise RuntimeError(
            f"the packages pin different versions: {', '.join(sorted(found))}"
        )
    return found.pop().removeprefix("v")


def folder(package):
    level, _, name = package.rpartition(".")
    return f"kix/packages/{level or 'stable'}/{name}"


def state(run, now=None):
    """Return a run's status, its conclusion once it has ended, or "lost"."""
    if run["status"] not in RUNNING:
        return run["conclusion"]
    began = datetime.datetime.fromisoformat(run["created_at"])
    lost = (now or datetime.datetime.now(datetime.UTC)) - began > LOST
    return "lost" if lost else run["status"]


def handled():
    """Return what the bump workflow already did, as four values.

    - the targets it acted on
    - the folders that an open issue or pull request covers
    - the day on which the pull request of each target was closed
    - the runs of each target, as a list of (state, run id, try), newest
      first, the order GitHub lists them in
    """
    targets, open_dirs, closed = set(), set(), {}
    creator = urllib.parse.quote(BOT)
    for item in pages(f"repos/{REPO}/issues?state=all&creator={creator}"):
        body = item.get("body") or ""
        if m := re.search(r"<!-- bump-target: (\S+) (\S+) -->", body):
            targets.add((m[1], m[2]))
            if item["state"] == "closed":
                day = datetime.datetime.fromisoformat(item["closed_at"]).date()
                closed.setdefault((m[1], m[2]), day)
        if item["state"] == "open" and (
            m := re.search(r"<!-- bump-dirs: ([^>]*) -->", body)
        ):
            open_dirs.update(m[1].split())
    runs = {}
    for workflow in (WORKFLOW, REBUILT):
        for run in pages(f"repos/{REPO}/actions/workflows/{workflow}/runs", limit=3):
            if m := TITLE.match(run.get("display_title") or ""):
                entry = (state(run), run["id"], int(m[3] or 1))
                runs.setdefault((m[1], m[2]), []).append(entry)
    return targets, open_dirs, closed, runs


def not_yet(entry, merged, today):
    """Say why a package with `every-days` must wait, or return None.

    `merged` is the day the pinned version reached main, or None when a
    person updated the package.
    """
    days = entry.get("every-days")
    if not days or not merged:
        return None
    turn = merged + datetime.timedelta(days=days)
    if today >= turn:
        return None
    return (
        f"this package is updated at most every {days} days, last on {merged}, "
        f"so its turn is on {turn}"
    )


def reason(run_id):
    """Return "refused", "untested", "stays", or None when a run failed otherwise."""
    failed = {
        step["name"]
        for job in pages(f"repos/{REPO}/actions/runs/{run_id}/jobs")
        for step in job.get("steps") or []
        if step["conclusion"] == "failure"
    }
    if REFUSED_STEP in failed:
        return "refused"
    if UNTESTED_STEP in failed:
        return "untested"
    return "stays" if STAYS_STEP in failed else None


def next_try(runs, reason=reason):
    """Return (the number of the next try, None), or (None, why there is none).

    `runs` lists (state, run id, try), newest first. The newest failed run
    decides, because an older one was already followed by another try.
    """
    if any(state in RUNNING for state, _, _ in runs):
        return None, "a bump run for this version is running"
    failed = next(((i, n) for state, i, n in runs if state in FAILED), None)
    if failed is None:
        return 1, None
    run_id, number = failed
    why = reason(run_id)
    # Neither says anything about the update. A test can be added any day.
    if why in ("refused", "untested"):
        return number, None
    if why == "stays":
        return None, "an agent decided against this version"
    if number >= TRIES:
        return None, (
            f"{TRIES} bump runs for this version failed, so the next release "
            "starts a new one"
        )
    return number + 1, None


def folders(entry):
    """Return the package folders that a bump of this entry may change."""
    return [folder(p) for p in entry["packages"] + entry.get("also", [])]


def running_folders(sources, runs):
    """Return a map from each folder that a running bump may change to its name.

    A run of REBUILT carries the name of a package, such as `stable.valkey`.
    No entry in `sources` has a dot in its name.
    """
    return {
        d: name
        for (name, _), states in runs.items()
        if any(state in RUNNING for state, _, _ in states)
        for d in (
            folders(sources[name])
            if name in sources
            else [rebuilt.folder(name)]
            if "." in name
            else []
        )
    }


def in_turn(behind, runs):
    """Sort the bumps: the package whose last bump started longest ago is first.

    A project may publish a release every day. Its bump would otherwise go
    first each time, and a package that shares a folder with it would never
    be bumped. Among packages without an earlier bump, the smallest step goes
    first.
    """
    last = {}
    for (name, _), states in runs.items():
        last[name] = max([last.get(name, 0), *(run_id for _, run_id, _ in states)])
    steps = {"patch": 0, "minor": 1, "major": 2}
    return sorted(
        behind, key=lambda r: (last.get(r["name"], 0), steps[r["step"]], r["name"])
    )


def one_per_folder(behind, busy):
    """Split the bumps into those that may start now and those that must wait.

    `busy` maps a folder to the bump that is changing it. A bump that may
    start takes its folders, so a later one in the list that shares a folder
    waits.
    """
    busy = dict(busy)
    free, held = [], []
    for r in behind:
        other = next((busy[d] for d in r["dirs"] if d in busy), None)
        if other:
            held.append(
                r | {"why": f"the bump of {other} changes the same package folder"}
            )
        else:
            busy.update(dict.fromkeys(r["dirs"], r["name"]))
            free.append(r)
    return free, held


def new_builds(found, targets, open_dirs, runs, busy):
    """Split the packages with rebuilt images into those to start and the others.

    `busy` maps a folder to the update that is due or running for it, which
    comes first.
    """
    start, wait = [], []
    for r in found:
        folder = r["dirs"][0]
        if (r["name"], r["target"]) in targets:
            why = "a pull request from the bump app names this build"
        elif folder in open_dirs:
            why = "an open issue or pull request from the bump app covers this package"
        elif folder in busy:
            why = f"the bump of {busy[folder]} changes the same package folder"
        else:
            r["try"], why = next_try(runs.get((r["name"], r["target"]), []))
        if why:
            wait.append(r | {"why": why})
        else:
            start.append(r)
    return start, wait


def dispatch_run(workflow, inputs):
    api(
        f"repos/{REPO}/actions/workflows/{workflow}/dispatches",
        {"ref": "main", "inputs": inputs},
    )


def main():
    args = sys.argv[1:]
    sources = tomllib.loads((Path(__file__).parent / "sources.toml").read_text())
    if args[:1] == ["--pinned"]:
        versions = {
            k: v["version"] for k, v in json.loads(Path(args[2]).read_text()).items()
        }
        print(pinned_version(args[1], sources[args[1]], versions))
        return 0
    dispatch = 0
    if "--dispatch" in args:
        i = args.index("--dispatch")
        dispatch = int(args[i + 1])
        del args[i : i + 2]
    versions = {
        k: v["version"] for k, v in json.loads(Path(args[0]).read_text()).items()
    }

    listed = {p for e in sources.values() for p in e["packages"]}
    unlisted = sorted(p for p, v in versions.items() if v and p not in listed)

    def check(item):
        name, entry = item
        try:
            pinned = pinned_version(name, entry, versions)
            found, releases = candidates(entry, pinned)
            newer = [(v, t) for v, t in found if key(v) > key(pinned)]
            return {
                "name": name,
                "entry": entry,
                "pinned": pinned,
                "newer": in_reach(newer, pinned, entry.get("through")),
                "releases": releases,
            }
        except Exception as e:  # noqa: BLE001 - one broken source must not stop the rest
            return {"name": name, "entry": entry, "error": str(e)[:300]}

    with ThreadPoolExecutor(12) as pool:
        results = list(pool.map(check, sources.items()))

    today = datetime.datetime.now(datetime.UTC).date()

    def choose(r):
        packages = r["entry"]["packages"] + r["entry"].get("also", [])
        # Ask once per entry. A folder can sit in two entries, such as
        # clickhouse-cluster, which follows both ClickHouse and its operator,
        # and each entry asks about it at its own versions.
        images = release_images(
            {
                p: {"from": r["pinned"], "to": [v for v, _ in r["newer"]]}
                for p in packages
            }
        )
        by_version = {
            v: [i for p in packages for i in images.get(p, {}).get(v, [])]
            for v, _ in r["newer"]
        }
        r["checked"] = any(by_version.values())

        def wait(tag):
            release = r["releases"] and r["releases"][tag]
            return too_new(tag, release, r["entry"]["repo"], today)

        try:
            r["found"], r["not_ready"] = pick(r["newer"], by_version, wait=wait)
        except subprocess.SubprocessError as e:
            r["error"] = f"the date of a tag could not be read: {str(e)[:300]}"
        except readiness.CouldNotCheck as e:
            r["error"] = f"a registry did not answer: {str(e)[:300]}"

    with ThreadPoolExecutor(12) as pool:
        list(pool.map(choose, [r for r in results if r.get("newer")]))

    targets, open_dirs, closed, runs = handled()
    behind, waiting, errors, not_ready, unchecked = [], [], [], [], []
    for r in results:
        if "error" in r:
            errors.append(r)
            continue
        if not r["newer"]:
            continue
        not_ready += [(r, version, why) for version, why in r["not_ready"]]
        if r["found"] is None:
            continue
        r["target"], r["tag"] = r["found"]
        if not r["checked"]:
            unchecked.append(r["name"])
        dirs = folders(r["entry"])
        if (r["name"], r["target"]) in targets:
            r["why"] = "an issue or pull request from the bump app names this version"
        elif open_dirs & set(dirs):
            r["why"] = (
                "an open issue or pull request from the bump app covers this package"
            )
        else:
            # The pull request of the pinned version closed when it merged.
            why = not_yet(r["entry"], closed.get((r["name"], r["pinned"])), today)
            if why is None:
                r["try"], why = next_try(runs.get((r["name"], r["target"]), []))
            if why:
                r["why"] = why
        if "why" in r:
            waiting.append(r)
        else:
            r["dirs"] = dirs
            r["step"] = step(r["pinned"], r["target"])
            behind.append(r)

    behind, held = one_per_folder(in_turn(behind, runs), running_folders(sources, runs))
    waiting += held
    started = []
    for r in behind[:dispatch]:
        dispatch_run(
            WORKFLOW,
            {
                "package": r["name"],
                "dirs": " ".join(r["dirs"]),
                "pinned": r["pinned"],
                "target": r["target"],
                "tag": r["tag"],
                "git": r["entry"]["repo"],
                "newer": " ".join(v for v, _ in r["not_ready"]),
                "try": str(r["try"]),
            },
        )
        started.append(r["name"])

    found, rebuilt_waiting, rebuilt_errors = rebuilt.find(WAIT, today)
    busy = running_folders(sources, runs)
    busy |= {d: r["name"] for r in behind + held for d in r["dirs"]}
    builds, held_builds = new_builds(found, targets, open_dirs, runs, busy)
    for r in builds[: max(0, dispatch - len(started))]:
        dispatch_run(
            REBUILT,
            {
                "package": r["name"],
                "target": r["target"],
                "images": json.dumps(r["images"]),
                "users": " ".join(r["users"]),
                "try": str(r["try"]),
            },
        )
        started.append(r["name"])

    out = ["## Package bumps", ""]
    if behind:
        out += [
            "| Package | Pinned | Target | Step | From | Bump |",
            "|---|---|---|---|---|---|",
        ]
        for r in behind:
            mark = "started" if r["name"] in started else "not started"
            out.append(
                f"| {r['name']} | {r['pinned']} | {r['target']} (`{r['tag']}`) | {r['step']} | {'tags' if r['releases'] is None else 'releases'} | {mark} |"
            )
    else:
        out.append("No package has a bump to start, apart from those listed below.")
    if unchecked:
        out += [
            "",
            "No image of these packages names the version, so their targets "
            f"were not checked against a registry: {', '.join(sorted(unchecked))}.",
        ]
    if not_ready:
        out += ["", "### Released, and not ready", ""]
        out += [
            "Each of these is newer than the target above, or than the pinned "
            "version when the package has no target. A bump starts once the "
            "registry has every image of the release, and the release is "
            f"{WAIT.days} days old or names a security fix.",
            "",
        ]
        out += [f"- {r['name']} {version}: {why}." for r, version, why in not_ready]
    if waiting:
        out += ["", "### Behind, and waiting", ""]
        out += [
            f"- {r['name']} {r['pinned']} to {r['target']}: {r['why']}."
            for r in waiting
        ]
    if builds or held_builds or rebuilt_waiting:
        out += ["", "### New builds of the images that packages pin", ""]
        out += [
            "The tag is the same, and the image behind it has other contents.",
            "",
        ]
        for r in builds:
            names = ", ".join(f"`{i['repository']}:{i['tag']}`" for i in r["images"])
            mark = "started" if r["name"] in started else "not started"
            out.append(f"- {r['name']} to {r['target']}, {names}: {mark}.")
        out += [f"- {r['name']} to {r['target']}: {r['why']}." for r in held_builds]
        out += [f"- {name}: {why}." for name, why in rebuilt_waiting]
    if errors or rebuilt_errors:
        out += ["", "### Could not check", ""]
        out += [f"- {r['name']}: {r['error']}" for r in errors]
        out += [f"- {name}: {error}" for name, error in rebuilt_errors]
    if unlisted:
        out += ["", "### Not in sources.toml", ""]
        out.append(
            "These packages set `meta.version` and name no upstream in `.github/bump/sources.toml`:"
        )
        out.append("")
        out += [f"- {p}" for p in unlisted]
    print("\n".join(out))
    return 1 if errors or rebuilt_errors or unlisted else 0


if __name__ == "__main__":
    sys.exit(main())
