#!/usr/bin/env python3
"""Move the images that upstream built again under the same tag.

Usage: rebuilt.py apply <package> <images>
       rebuilt.py tests <package>...
       rebuilt.py clusters <images> <tests>

A publisher can build an image again without a new version, for example on a
newer base image. The tag then points to the new build, and the package keeps
the digest of the old one. `detect.py` calls `find` once a day and starts
`bump-rebuilt.yml` for each package folder with such an image.

A build counts only when its layers or its settings differ from the pinned
one on a platform that Kix needs. An index can change while the image stays
the same, and moving to it would restart pods for nothing. The new build must
have every platform of the pinned one, and the tag must have pointed to it for
as long as a release has to wait.

`bump-rebuilt.yml` uses the commands:

`apply` puts the new digests into the package's folder and writes a change
record.

`tests` prints, as JSON, the test clusters that can test each package. It
exits with 1 when a package has none. No agent looks at such an update, so a
package that stores data needs a test that reads the data back. The data script
of a cluster names the packages it tests in a line `# covers: <package>...`.

`clusters` prints the clusters to use. Each must build with a new digest in it,
and together they must have all of them.

<images> is a JSON list of `{repository, tag, old, new}`. A package is
`stable.<name>` or `experimental.<name>`. `find` needs `crane` and `nix`, and
`clusters` needs `nix`.
"""

import datetime
import functools
import hashlib
import importlib.util
import json
import re
import subprocess
import sys
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import readiness

ROOT = Path("kix/packages")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
COVERS = re.compile(r"^# covers: (.+)$", re.M)

_spec = importlib.util.spec_from_file_location(
    "upgrade_package", Path(__file__).parents[2] / "scripts/upgrade-package.py"
)
upgrade = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(upgrade)


def folder(package):
    return str(ROOT / package.replace(".", "/"))


# --- find --------------------------------------------------------------------


@functools.cache
def manifests(ref):
    """Return the image of each platform behind `ref`, by `os/architecture`.

    Docker Hub counts each manifest read against its pull limit, so this and
    `contents` read each one once.
    """
    repository = ref.partition("@")[0]
    manifest = readiness.crane_json("manifest", ref)
    if "manifests" in manifest:
        return {
            f"{m['platform']['os']}/{m['platform']['architecture']}": (
                f"{repository}@{m['digest']}"
            )
            for m in manifest["manifests"]
            if "platform" in m
        }
    config = readiness.crane_json("config", ref)
    return {f"{config['os']}/{config['architecture']}": ref}


@functools.cache
def contents(ref):
    """Return the layers and the settings of an image, and when it was built.

    Labels are left out, because many name only the time of the build.
    """
    config = readiness.crane_json("config", ref)
    settings = {k: v for k, v in (config.get("config") or {}).items() if k != "Labels"}
    return (config["rootfs"]["diff_ids"], settings), config.get("created")


def get(url):
    with urllib.request.urlopen(url, timeout=60) as resp:
        return json.loads(resp.read())


def pushed(repository, tag, created):
    """Return the day since when the tag points to its image.

    The registry's own date is better than the one in the image, which the
    publisher writes and which can be a fixed day long ago. A registry that
    does not say it without a login leaves only the image's own date, which
    `created` returns.
    """
    host, _, path = repository.partition("/")
    try:
        if host == "docker.io":
            space, _, name = path.partition("/")
            url = f"https://hub.docker.com/v2/namespaces/{space}/repositories/{name}/tags/{tag}"
            when = datetime.datetime.fromisoformat(get(url)["tag_last_pushed"])
        elif host == "quay.io":
            url = f"https://quay.io/api/v1/repository/{path}/tag/?onlyActiveTags=true&specificTag={tag}"
            start = get(url)["tags"][0]["start_ts"]
            when = datetime.datetime.fromtimestamp(start, datetime.UTC)
        else:
            when = datetime.datetime.fromisoformat(created())
    except (OSError, ValueError, LookupError, TypeError) as e:
        raise readiness.CouldNotCheck(
            f"no date for `{repository}:{tag}`: {str(e)[:200]}"
        ) from e
    return when.astimezone(datetime.UTC).date()


def check(repository, tag, old, wait, today):
    """Return (the new digest, None), (None, why not), or (None, None)."""
    ref = f"{repository}:{tag}"
    got = readiness.crane("digest", ref)
    if got.returncode != 0:
        if any(code in got.stderr for code in readiness.ABSENT):
            return None, None
        raise readiness.CouldNotCheck(got.stderr.strip()[-300:])
    new = got.stdout.strip()
    if new == old:
        return None, None
    after = manifests(f"{repository}@{new}")
    # A registry can delete a build that no tag points to any more.
    pinned = f"{repository}@{old}"
    before = manifests(pinned) if readiness.exists(pinned) else {}
    need = {readiness.ALWAYS} | (set(readiness.PLATFORMS) & set(before))
    if lacking := sorted(need - set(after)):
        return None, f"the new build has no {' or '.join(lacking)} image"
    # `any` stops at the first platform that differs, which saves reads.
    if not any(
        p not in before or contents(before[p])[0] != contents(after[p])[0]
        for p in sorted(need)
        if before.get(p) != after[p]
    ):
        return None, None
    day = pushed(
        repository, tag, lambda: max(contents(after[p])[1] or "" for p in need)
    )
    if today < day + wait:
        return None, f"the build came out on {day}, so it waits until {day + wait}"
    return new, None


def homes():
    """Return the package folders that hold each digest."""
    found = {}
    for path in ROOT.glob("*/*/**/*.nix"):
        home = ".".join(path.relative_to(ROOT).parts[:2])
        for digest in DIGEST.findall(path.read_text()):
            found.setdefault(digest, set()).add(home)
    return found


def pins(images, found):
    """Return each pinned image by (home, repository, tag, digest), with its users.

    The home is the package whose folder holds the digest: the package itself,
    or a sibling whose image it reads. An image of the library has no home.
    `library_images.py` moves those.
    """
    users = {}
    for level, packages in images.items():
        for name, options in packages.items():
            package = f"{level}.{name}"
            for i in options:
                if not (i["repository"] and i["tag"] and i["digest"]):
                    continue
                held = found.get(i["digest"], set())
                home = package if package in held else min(held, default=None)
                if home:
                    pin = (home, i["repository"], i["tag"], i["digest"])
                    users.setdefault(pin, set()).add(package)
    return users


def target(images):
    """Return a name for the new builds, which a later build does not have."""
    new = sorted({i["new"].removeprefix("sha256:") for i in images})
    one = new[0] if len(new) == 1 else hashlib.sha256("".join(new).encode()).hexdigest()
    return f"build-{one[:12]}"


def by_registry(errors):
    """Return one line for each registry, since one fault often meets all its images."""
    found = {}
    for repository, error in errors:
        found.setdefault(repository.partition("/")[0], []).append((repository, error))
    return [
        (f"images on `{host}` ({len(e)}), such as `{e[0][0]}`", e[0][1])
        for host, e in sorted(found.items())
    ]


def find(wait, today, images=None):
    """Return the packages with rebuilt images, those that wait, and the errors.

    Each package is a dict with its name, target, folder, images, and the
    packages that use one of the images.
    """
    users = pins(images or readiness.default_images("./."), homes())

    def ask(ref):
        try:
            return ref, *check(*ref, wait, today), None
        except (readiness.CouldNotCheck, subprocess.SubprocessError) as e:
            return ref, None, None, " ".join(str(e).split())[-300:]

    with ThreadPoolExecutor(12) as pool:
        answers = list(pool.map(ask, sorted({pin[1:] for pin in users})))
    new = {ref: digest for ref, digest, _, _ in answers if digest}
    waiting = [(f"`{r[0]}:{r[1]}`", why) for r, _, why, _ in answers if why]
    errors = by_registry([(r[0], error) for r, _, _, error in answers if error])

    packages = {}
    for (home, *ref), who in sorted(users.items()):
        if tuple(ref) not in new:
            continue
        repository, tag, old = ref
        p = packages.setdefault(
            home, {"name": home, "dirs": [folder(home)], "images": [], "users": set()}
        )
        p["images"].append(
            {"repository": repository, "tag": tag, "old": old, "new": new[tuple(ref)]}
        )
        p["users"] |= who
    out = [
        p | {"target": target(p["images"]), "users": sorted(p["users"])}
        for p in packages.values()
    ]
    return out, waiting, errors


# --- apply -------------------------------------------------------------------


def record(package, images):
    refs = [f"`{i['repository']}:{i['tag']}@{i['new']}`" for i in images]
    names = [f"`{i['repository']}:{i['tag']}`" for i in images]
    name = package.removeprefix("stable.").replace(".", "/")
    one = len(images) == 1
    return f"""+++
kind = "note"
packages = ["{name}"]
+++
`{name}` uses {"a newer build" if one else "newer builds"} of {" and ".join(names)}. The {"version is" if one else "versions are"} the same. The first deploy after the upgrade replaces the pods, or runs the Jobs again, that use {"it" if one else "them"}. If you mirror images, add {" and ".join(refs)} to your registry.
"""


def apply(package, images):
    """Move the digests in the package's folder, and write the change record."""
    for i in images:
        if not DIGEST.fullmatch(i["old"]) or not DIGEST.fullmatch(i["new"]):
            raise SystemExit(f"not a digest: {i}")
        if not re.fullmatch(r"[a-z0-9./_-]+:[\w.-]+", f"{i['repository']}:{i['tag']}"):
            raise SystemExit(f"not an image: {i}")
        changed = 0
        for path in Path(folder(package)).rglob("*.nix"):
            text = path.read_text()
            if i["old"] in text:
                path.write_text(text.replace(i["old"], i["new"]))
                changed += 1
        if not changed:
            raise SystemExit(f"{folder(package)} does not pin {i['old']}")
    Path(f"changes/rebuilt-{package.replace('.', '-')}.md").write_text(
        record(package, images)
    )


# --- tests -------------------------------------------------------------------


def read_clusters():
    """Return the code of each test cluster that kind can run, and what it covers."""
    files = {str(p): p.read_text() for p in Path("clusters").glob("**/*.nix")}
    code, covers = {}, {}
    for data in sorted(Path("clusters").glob("test-*.kind.json")):
        key = data.name.removeprefix("test-").removesuffix(".kind.json")
        name = f"clusters/test-{key}.nix"
        if name not in files or json.loads(data.read_text()).get("script"):
            continue
        code[key] = upgrade.reads(files, name, set())
        script = Path(f"clusters/test-{key}.data.sh")
        named = COVERS.search(script.read_text()) if script.exists() else None
        covers[key] = named[1].split() if named else []
    return code, covers


def tests_for(package, code, covers, stores):
    """Return the clusters that can test a package, the best one first.

    `stores` says whether the package stores data. Then only a cluster whose
    data script covers the package will do.
    """
    level, name = package.split(".")
    if stores:
        return [key for key in code if package in covers[key]]
    attribute = rf"(?<!experimental\.)(?<![\w-]){name}(?![\w-])"
    if level == "experimental":
        attribute = rf"experimental\.{name}(?![\w-])"
    fits = [key for key in code if re.search(attribute, code[key])]
    return sorted(fits, key=lambda key: (key != name, not covers[key], key))


def tests(packages):
    code, covers = read_clusters()
    found, missing = {}, []
    for package in packages:
        stores = upgrade.stores_data([folder(package)])
        found[package] = tests_for(package, code, covers, stores)
        if not found[package]:
            missing.append(
                f"{package} stores data, and no data script in clusters/ covers it. Write "
                "one, as scripts/upgrade-package.py describes, and name the package in "
                "its line `# covers:`."
                if stores
                else f"no test cluster deploys {package} on kind"
            )
    return found, missing


def build(cluster):
    words = [*upgrade.NIX, "run", ".#kix", "--", "build", cluster, "-o", "json"]
    return upgrade.run(*words).stdout


def clusters(images, found, build=build):
    """Return the clusters to test, and the images that none of them deploys."""
    built, chosen = {}, []
    new = {i["new"]: f"{i['repository']}:{i['tag']}" for i in images}
    for candidates in found.values():
        for key in candidates:
            if key not in built:
                built[key] = build(key)
            if any(digest in built[key] for digest in new):
                if key not in chosen:
                    chosen.append(key)
                break
    left = [n for d, n in new.items() if not any(d in built[key] for key in chosen)]
    return chosen, left


def main():
    match sys.argv[1:]:
        case ["apply", package, images]:
            apply(package, json.loads(images))
        case ["tests", *packages] if packages:
            found, missing = tests(packages)
            print(json.dumps(found))
            for why in missing:
                print(f"::error::{why}", file=sys.stderr)
            return 1 if missing else 0
        case ["clusters", images, found]:
            chosen, left = clusters(json.loads(images), json.loads(found))
            print(" ".join(chosen))
            for name in left:
                print(f"::error::no test of {name}", file=sys.stderr)
            return 1 if left or not chosen else 0
        case _:
            print(__doc__, file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
