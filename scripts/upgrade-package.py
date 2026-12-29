#!/usr/bin/env python3
"""Read what changed upstream, test an upgrade on kind, and check the test.

Run it from the repository root, with your changes committed.
It uses only the standard library, and `git`, `nix`, `kind`, and `kubectl`.

    upgrade-package.py read <package folder> <old version> <new version>
                       --git <url> --tag <new tag> [--old-tag <tag>] [--out <folder>]

`read` prints about two pages: the published advisories that the update fixes
or does not fix, the lines of upstream's notes that often matter, the changes
that upstream marks as breaking, the files that changed in groups, the changed
fields of the package's vendored definitions, and what to check again in the
package. The full texts are in the folder, and each part names its file.

    upgrade-package.py test <cluster> <old commit> [--with <patch>] [--only-old]
                       [--name <kind name>] [--kubeconfig <file>] [--out <folder>]

`test` creates a kind cluster with scripts/kind-for-test.sh and deploys the
old commit, HEAD, the old commit, and HEAD again. It writes data at the first
two steps and reads all of it at each later one. The result is `result.json`
in the folder. Going back can be impossible for a package, so a failure there
is a result and not a failed test. A step passes when the deploy passed, every
pod has been ready and unchanged for 90 seconds, and the data is right.

A step with the new version also fails when a container was killed for memory,
which a pod that is ready again hides. Restarts and containers that use more
than 80% of their memory limit are only named. `new-warnings.txt` in the
folder has the kinds of warnings in the pods' logs that the old version did
not print.

`--only-old` stops after the first step. A later call goes on from there.
`--with` applies a patch to HEAD for the test, such as one that lets another
package accept the new version. The result names the files it changes.

The data comes from `clusters/test-<cluster>.data.sh`, when that file exists.
`test` calls it with KUBECONFIG set, and with one of:

    write <label>   write data that carries the label. A second call with the
                    same label must succeed too.
    read <label>    exit with 0 only when all data with the label is intact.

    upgrade-package.py risk <old version> <new version> <package folder>...

`risk` prints why an update needs the whole test, or nothing when it does
not. The reasons are vendored definitions, stored data, and a version that
crosses a major or more than one minor release.

    upgrade-package.py cannot-test <commit> <package folder>

`cannot-test` prints why `test` cannot test the package, or nothing when it
can. It reads the commit and not the checkout, so an update cannot change the
answer. The reason is the `kind-limit` in .github/bump/sources.toml, or that
no cluster with a `.kind.json` deploys the package, except those that have
their own test script.

    upgrade-package.py check <base commit> <result.json>

`check` holds the commits since the base against the result of a test. It
fails when the upgrade did not pass, when the package changed after the test,
and when the result shows something that no change record tells users. It
prints each new sentence that speaks of a test or of going back, for the
reader to compare.

    upgrade-package.py wait <process id> <log file>

`wait` returns when the process has ended, or after 230 seconds, and prints
the end of its log. An agent that waits longer in one command pays for its
whole context again, because the model's cache lasts five minutes. One that
looks more often pays for each look.

Exit status: 0 when all is well, 1 when a test or a check failed, 2 on a
usage error, 3 when the cluster has its own test script.
"""

import argparse
import hashlib
import io
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
import urllib.request
from pathlib import Path

NIX = ["nix", "--extra-experimental-features", "nix-command flakes pipe-operators"]
STEPS = ["old", "upgrade", "going back", "upgrade again"]


def run(*command, cwd=None, check=True, **more):
    done = subprocess.run(command, cwd=cwd, capture_output=True, text=True, **more)
    if check and done.returncode:
        sys.exit(f"{shlex.join(command)} failed:\n{done.stderr.strip()[-2000:]}")
    return done


def git(*args, cwd=None, check=True):
    return run("git", *args, cwd=cwd, check=check).stdout.strip()


def tail(text, lines=6):
    kept = [x for x in text.splitlines() if x.strip()]
    return "\n".join(x[:300] for x in kept[-lines:])


# --- test --------------------------------------------------------------------


def built(tree, cluster):
    """Return a checksum of the cluster's manifests, and why a build failed."""
    done = run(
        *NIX,
        "run",
        ".#kix",
        "--",
        "build",
        cluster,
        "-o",
        "json",
        cwd=tree,
        check=False,
    )
    if done.returncode:
        errors = [x for x in done.stderr.splitlines() if not x.startswith("warning:")]
        return None, tail("\n".join(errors), 12)
    return hashlib.sha256(done.stdout.encode()).hexdigest(), None


def why_stopped(log):
    """Return the last Kix error with an id, and the four lines after it."""
    lines = [x for x in log.splitlines() if x.strip()]
    found = [i for i, x in enumerate(lines) if re.match(r"\W*\[K\d{4}\]", x)]
    return "\n".join(x.strip()[:300] for x in lines[found[-1] :][:5]) if found else ""


def not_done(pod):
    return pod["status"].get("phase") != "Succeeded"


def containers(status):
    return (status.get("initContainerStatuses") or []) + (
        status.get("containerStatuses") or []
    )


def memory(size):
    """Return an amount of memory such as 512Mi in bytes, or 0 when it has none."""
    found = re.fullmatch(r"([\d.]+)([KkMGT]?)(i?)", str(size))
    if not found:
        return 0
    number, unit, binary = found.groups()
    return float(number) * (1024 if binary else 1000) ** " KMGT".index(
        unit.upper() or " "
    )


def why_not_ready(pod):
    """Return why a pod is not ready, or an empty text."""
    status = pod["status"]
    conditions = {c["type"]: c for c in status.get("conditions") or []}
    if conditions.get("Ready", {}).get("status") == "True":
        return ""
    for container in containers(status):
        states = [container.get("state") or {}, container.get("lastState") or {}]
        for state in states:
            for kind in ("waiting", "terminated"):
                about = state.get(kind) or {}
                if about.get("reason") not in (None, "Completed"):
                    return f"{container['name']} {about['reason']}"
    scheduled = conditions.get("PodScheduled", {})
    return scheduled.get("message") or status.get("phase") or "not ready"


def strained(pods, summaries):
    """Return the containers killed for memory, and those that restarted or
    use more than 80% of their memory limit.

    An operator can report ready while its helper pods are killed again and
    again, so the wait for ready pods does not find this.
    """
    killed, tight, limits = [], [], {}
    for pod in pods:
        where = f"{pod['metadata']['namespace']}/{pod['metadata']['name']}"
        for c in pod["spec"]["containers"]:
            limits[f"{where}/{c['name']}"] = memory(
                c.get("resources", {}).get("limits", {}).get("memory", "0")
            )
        for c in containers(pod["status"]):
            ends = [
                (c.get(k) or {}).get("terminated") or {} for k in ("state", "lastState")
            ]
            times = f"{where}/{c['name']}, restarts: {c['restartCount']}"
            if any(e.get("reason") == "OOMKilled" for e in ends):
                killed.append(times)
            elif c["restartCount"]:
                tight.append(f"{times}, last exit code: {ends[1].get('exitCode')}")
    for pod in (p for s in summaries for p in s.get("pods") or []):
        where = f"{pod['podRef']['namespace']}/{pod['podRef']['name']}"
        for c in pod.get("containers") or []:
            used = (c.get("memory") or {}).get("workingSetBytes", 0)
            limit = limits.get(f"{where}/{c['name']}")
            if limit and used > 0.8 * limit:
                tight.append(
                    f"{where}/{c['name']} uses {used / limit:.0%} of its memory limit"
                )
    return sorted(killed), sorted(tight)


WARNS = re.compile(
    r"\b(warn(ing)?|error|fatal|panic|deprecated|not recommended)\b", re.I
)
VARIES = re.compile(r"\x1b\[[\d;]*m|\b[0-9a-f]{8,}\b|\d+")


class Test:
    def __init__(self, args):
        self.root = Path(git("rev-parse", "--show-toplevel"))
        self.cluster = args.cluster
        self.name = args.name or f"upgrade-{args.cluster}"
        self.out = Path(args.out or f"{tempfile.gettempdir()}/{self.name}").resolve()
        self.out.mkdir(parents=True, exist_ok=True)
        self.kubeconfig = str(
            Path(args.kubeconfig or self.out / "kubeconfig").resolve()
        )
        self.file = self.out / "result.json"
        data = self.root / f"clusters/test-{args.cluster}.data.sh"
        self.data = data if data.exists() else None
        self.trees = {}

    def tree(self, name, commit):
        """Check a commit out in a folder of its own."""
        folder = Path(tempfile.mkdtemp(prefix=f"upgrade-{name}-"))
        git("worktree", "add", "-q", "--detach", "--force", str(folder), commit)
        self.trees[name] = folder
        return folder

    def data_sum(self):
        return hashlib.sha256(self.data.read_bytes()).hexdigest() if self.data else None

    def clean_up(self):
        for folder in self.trees.values():
            git("worktree", "remove", "--force", str(folder), check=False)

    def kind(self, *more):
        script = str(self.root / "scripts/kind-for-test.sh")
        options = ["--name", self.name, "--kubeconfig", self.kubeconfig]
        return run(script, self.cluster, *options, *more, cwd=self.root, check=False)

    def save(self, result):
        self.file.write_text(json.dumps(result, indent=2) + "\n")

    def command(self, words, log, cwd):
        """Run a command with its output in a log. Return (passed, last lines)."""
        env = os.environ | {"KUBECONFIG": self.kubeconfig}
        with log.open("w") as f:
            done = subprocess.run(words, cwd=cwd, env=env, stdout=f, stderr=f)
        return done.returncode == 0, tail(log.read_text(errors="replace"))

    def data_calls(self, step):
        """Return the calls of the data script after a step."""
        labels = {"old": [], "upgrade": ["old"]}.get(step, ["old", "new"])
        calls = [("read", x) for x in labels]
        fresh = {"old": "old", "upgrade": "new"}.get(step)
        return calls + ([("write", fresh), ("read", fresh)] if fresh else [])

    def step(self, name, deploy, number, known):
        """Deploy one version, then read and write data. Return what happened.

        `known` holds the memory kills that the steps before this one found.
        """
        tree = self.trees["old" if name in ("old", "going back") else "new"]
        log = self.out / f"{number}-{name.replace(' ', '-')}.log"
        began = time.monotonic()
        passed, last = self.command(["env", *deploy], log, tree)
        step = {"step": name, "deploy": "passed" if passed else "failed"}
        step |= {"command": shlex.join(deploy), "log": str(log), "data": []}
        if not passed:
            step["error"] = why_stopped(log.read_text()) or last
        elif wrong := self.settle():
            passed = False
            step["error"] = f"15 minutes after the deploy:\n{wrong}"
        elif self.data:
            for i, call in enumerate(self.data_calls(name)):
                data_log = self.out / f"{number}-{i}-{'-'.join(call)}.log"
                passed, last = self.command(
                    [str(self.data), *call], data_log, self.root
                )
                step["data"].append(f"{' '.join(call)}: {'ok' if passed else 'FAILED'}")
                if not passed:
                    step["error"] = f"{' '.join(call)}: {last}"
                    step["log"] = str(data_log)
                    break
        killed, step["tight"] = strained(self.get("pods"), self.memory_in_use())
        step["killed"] = [k for k in killed if k not in known]
        # Only the new version fails for a kill: a fault of the old version
        # must not stop the update that may repair it.
        if step["killed"] and name in ("upgrade", "upgrade again"):
            passed = False
            step["error"] = "\n".join(
                [*filter(None, [step.get("error")]), "killed for memory:"]
                + step["killed"]
            )
        self.warnings(name)
        step["passed"] = passed
        step |= self.running()
        step["seconds"] = round(time.monotonic() - began)
        return step

    def get(self, what):
        words = ["kubectl", "--kubeconfig", self.kubeconfig, "get", what]
        done = run(*words, "-A", "-o", "json", check=False)
        return json.loads(done.stdout)["items"] if not done.returncode else []

    def memory_in_use(self):
        """Return what each node's kubelet measures of its containers."""
        kubectl = ["kubectl", "--kubeconfig", self.kubeconfig, "get", "--raw"]
        nodes = [n["metadata"]["name"] for n in self.get("nodes")]
        answers = [
            run(*kubectl, f"/api/v1/nodes/{n}/proxy/stats/summary", check=False)
            for n in nodes
        ]
        return [json.loads(a.stdout) for a in answers if not a.returncode]

    def warnings(self, name):
        """Keep the kinds of warnings in the pods' logs, one line of each.

        After the upgrade, write those that the old version did not have.
        """
        found = {}
        for pod in self.get("pods"):
            where, meta = ["-n", pod["metadata"]["namespace"]], pod["metadata"]
            logs = ["kubectl", "--kubeconfig", self.kubeconfig, "logs", *where]
            for c in pod["spec"]["containers"]:
                text = run(
                    *logs, meta["name"], "-c", c["name"], "--tail=2000", check=False
                ).stdout
                for x in filter(WARNS.search, text.splitlines()):
                    found.setdefault(f"{c['name']}: {VARIES.sub('#', x)[:160]}", x)
        old = self.out / "warnings-old.json"
        if name == "old":
            old.write_text(json.dumps(sorted(found)))
        elif name == "upgrade" and old.exists():
            known = json.loads(old.read_text())
            new = [
                f"{k.split(':')[0]}: {x[:300]}"
                for k, x in found.items()
                if k not in known
            ]
            (self.out / "new-warnings.txt").write_text("\n".join(new))

    def settle(self, quiet=90, limit=900):
        """Wait until every pod is ready and none has changed for a while.

        An operator can start to replace pods after the deploy has ended.
        Return what is wrong with the pods that are not ready in time.
        """
        end, before, since = time.monotonic() + limit, None, time.monotonic()
        while True:
            pods = [p for p in self.get("pods") if not_done(p)]
            now = {(p["metadata"]["uid"], why_not_ready(p)) for p in pods}
            if now != before:
                before, since = now, time.monotonic()
            bad = [
                f"pod {p['metadata']['namespace']}/{p['metadata']['name']}: {why}"
                for p in pods
                if (why := why_not_ready(p))
            ]
            if pods and not bad and time.monotonic() - since >= quiet:
                return ""
            if time.monotonic() > end:
                return "\n".join(bad[:6]) or "the pods still change"
            time.sleep(5)

    def running(self):
        """Return the versions and images that the cluster runs."""
        versions = {
            f"{i['metadata']['namespace']}/{i['metadata']['name']}": i["spec"][
                "version"
            ]
            for i in self.get("packageinstances.kix.run")
            if (i.get("spec") or {}).get("version")
        }
        images = {
            s["image"]
            for pod in self.get("pods")
            for s in (pod.get("status") or {}).get("containerStatuses") or []
        }
        return {"versions": versions, "images": sorted(images)}

    def run(self, args):
        dry = self.kind("--dry-run")
        if dry.returncode:
            print(dry.stderr.strip(), file=sys.stderr)
            return dry.returncode
        deploy = shlex.split(dry.stdout.strip().splitlines()[-1])

        head = git("rev-parse", "HEAD")
        old = git("rev-parse", f"{args.old}^{{commit}}")
        new_tree, old_tree = self.tree("new", head), self.tree("old", old)
        changed = []
        if args.patch:
            git("apply", "--index", str(Path(args.patch).resolve()), cwd=new_tree)
            changed = git("diff", "--cached", "--name-only", cwd=new_tree).splitlines()

        # The update may repair the test cluster, so the old version takes
        # its definition too, unless that needs something only HEAD has.
        git("checkout", head, "--", "clusters", cwd=old_tree)
        old_build, refused = built(old_tree, self.cluster)
        if refused:
            git("checkout", old, "--", "clusters", cwd=old_tree)
            old_build, refused = built(old_tree, self.cluster)
        if refused:
            print(f"The old version does not build:\n{refused}")
            return 1

        exists = self.name in run("kind", "get", "clusters", check=False).stdout.split()
        try:
            before = json.loads(self.file.read_text())
        except (OSError, ValueError):
            before = {}
        steps = before.get("steps", []) if exists else []
        goes_on = [s["step"] for s in steps] == ["old"] and steps[0]["passed"]
        was = {"commit": old, "build": old_build, "data": self.data_sum()}
        if not goes_on or before["old"] != was:
            steps = []
            if exists and not before:
                print(
                    f"A kind cluster {self.name} exists, and it is not from this test."
                )
                return 2
            if exists:
                run("kind", "delete", "cluster", "--name", self.name)
            made = self.kind()
            if made.returncode:
                print(tail(made.stdout + made.stderr, 20))
                return 1

        result = {
            "cluster": self.cluster,
            "old": was,
            "new": {"commit": head, "local_change": changed},
            "data": str(self.data.relative_to(self.root)) if self.data else None,
            "steps": steps,
        }

        def add(name):
            known = [k for s in steps for k in s.get("killed", [])]
            step = self.step(name, deploy, STEPS.index(name) + 1, known)
            steps.append(step)
            self.save(result)
            print(line(step), flush=True)
            return step["passed"]

        if not steps and not add("old"):
            return 1
        if args.only_old:
            return 0
        result["new"]["build"], refused = built(new_tree, self.cluster)
        if refused:
            result["refused"] = refused
            self.save(result)
            print(
                f"HEAD does not build:\n{refused}\n\nIf another package refuses the new "
                "version, change that package in a patch, and test with `--with <patch>`."
            )
            return 1
        if add("upgrade"):
            add("going back")
            add("upgrade again")
        self.save(result)
        print(f"\n{summary(result)}\nThe result is in {self.file}.")
        return 0 if passed(result) else 1


def line(step):
    text = f"{step['step']}: {'passed' if step['passed'] else 'FAILED'}"
    text += f" in {step['seconds']} s"
    if step["data"]:
        text += f" ({', '.join(step['data'])})"
    if step.get("error"):
        text += (
            "\n    "
            + step["error"].replace("\n", "\n    ")
            + f"\n    Log: {step['log']}"
        )
    elif step.get("killed"):
        text += f"\n    killed for memory: {'; '.join(step['killed'])}"
    if step.get("tight"):
        text += f"\n    look at: {'; '.join(step['tight'])}"
    return text


def of(result, name):
    """Return whether a step passed, or None when it did not run."""
    return {s["step"]: s["passed"] for s in result["steps"]}.get(name)


def stopped(result, name):
    """Return the error of a step whose deploy did not finish, or None."""
    for step in result["steps"]:
        if step["step"] == name and step.get("deploy") == "failed":
            return step["error"].splitlines()[0]
    return None


def passed(result):
    """Say whether the upgrade works. Only going back may fail."""
    works = of(result, "old") and of(result, "upgrade")
    return bool(works and (of(result, "upgrade again") or not of(result, "going back")))


def summary(result):
    parts = [f"The upgrade {'passed' if passed(result) else 'FAILED'}."]
    back = of(result, "going back")
    if back is None:
        parts.append("Going back was not tried.")
    elif back:
        parts.append("Going back works.")
    elif stop := stopped(result, "going back"):
        parts.append(f"Going back FAILS, because the deploy stops: {stop}")
    elif of(result, "upgrade again"):
        parts.append("Going back FAILS, and upgrading again repairs the cluster.")
    else:
        parts.append(
            "Going back FAILS, and upgrading again does not repair the cluster."
        )
    if not result["data"]:
        parts.append("No data was written, because the cluster has no data script.")
    if result["new"]["local_change"]:
        files = ", ".join(result["new"]["local_change"])
        parts.append(f"Tested with a local change to {files}.")
    return " ".join(parts)


# --- check -------------------------------------------------------------------

KEEPS_DATA = re.compile(
    r"volumeClaimTemplates|PersistentVolumeClaim|touches-data|dataVersion"
    r"|\bstorage(\s*\?|\.size)|contracts(\.stable|\.experimental)?\.(postgres|mysql|clickhouse|redis|valkey)",
    re.I,
)
CLAIM = re.compile(
    r"\b(tested|verified|going back|go(es)? back|roll(s|ed|ing)? back|downgrad\w+"
    r"|no data step|without a data step|data (is|stays|was) intact)\b",
    re.I,
)


def numbers(version):
    return [int(n) for n in re.findall(r"\d+", version)]


def risk(args):
    a, b = (numbers(v) + [0, 0] for v in (args.old, args.new))
    if a[0] != b[0]:
        print(f"{args.old} to {args.new} crosses a major version")
    elif b[1] - a[1] > 1:
        print(f"{args.old} to {args.new} crosses more than one minor version")
    else:
        for folder in map(Path, args.folders):
            if (folder / "crds").is_dir():
                print(f"{folder} vendors definitions")
                break
            if any(KEEPS_DATA.search(f.read_text()) for f in folder.rglob("*.nix")):
                print(f"{folder} keeps data")
                break
    return 0


def files_at(commit, *paths):
    """Return the text of each file at a commit, with links followed."""
    words = ["git", "archive", "--format=tar", commit, *paths]
    done = subprocess.run(words, stdout=subprocess.PIPE, check=True)
    texts, links = {}, {}
    with tarfile.open(fileobj=io.BytesIO(done.stdout)) as tar:
        for entry in tar:
            if entry.issym():
                links[entry.name] = os.path.join(
                    os.path.dirname(entry.name), entry.linkname
                )
            elif entry.isfile():
                texts[entry.name] = tar.extractfile(entry).read().decode()
    return texts | {k: texts.get(os.path.normpath(v), "") for k, v in links.items()}


def reads(files, name, seen):
    """Return the code of a cluster and of the files it imports."""
    # Nearly every cluster imports the approvals, which name many packages.
    if name in seen or name not in files or name.endswith("/approvals.nix"):
        return ""
    seen.add(name)
    code = re.sub(r"(^|\s)#.*", "", files[name])
    folder = os.path.dirname(name)
    imports = re.findall(r"(?<![\w.])\.\.?/[\w./-]+\.nix", code)
    return code + "".join(
        reads(files, os.path.normpath(os.path.join(folder, i)), seen) for i in imports
    )


def why_not_testable(files, folder):
    level, name = Path(folder).parts[-2:]
    package = name if level == "stable" else f"{level}.{name}"
    for entry in tomllib.loads(files[".github/bump/sources.toml"]).values():
        if package in entry["packages"] and entry.get("kind-limit"):
            return f"a kind cluster cannot run all of it: {entry['kind-limit']}"
    scripts = set()
    for data in (f for f in files if f.endswith(".kind.json")):
        cluster = data.replace(".kind.json", ".nix")
        if re.search(rf"(?<![\w-]){name}(?![\w-])", reads(files, cluster, set())):
            script = json.loads(files[data]).get("script")
            if not script:
                return ""
            scripts.add(script)
    if scripts:
        return f"its test clusters have their own scripts: {', '.join(sorted(scripts))}"
    return "no test cluster deploys it on kind"


def cannot_test(args):
    files = files_at(args.commit, "clusters", ".github/bump/sources.toml")
    if why := why_not_testable(files, args.folder):
        print(why)
    return 0


def added_records(base):
    files = git("diff", "--name-only", "--diff-filter=A", base, "HEAD", "--", "changes")
    return [Path(f).read_text() for f in files.splitlines() if f.endswith(".md")]


def claims(base):
    """Return the new lines that speak of a test or of going back."""
    paths = ["changes", "kix/packages", "docs/src/content"]
    found, name = [], ""
    for text in git(
        "diff", "-U0", "--dst-prefix=b/", base, "HEAD", "--", *paths
    ).splitlines():
        if text.startswith("+++ "):
            name = text[6:]
        elif text.startswith("+") and not name.endswith(".json"):
            for sentence in re.split(r"(?<=[.!?])\s+", text[1:].strip(" #")):
                if CLAIM.search(sentence):
                    found.append(f"{name}: {sentence[:240]}")
    return found


def check(args):
    try:
        result = json.loads(Path(args.result).read_text())
    except (OSError, ValueError):
        print(f"FAIL   there is no result of an upgrade test in {args.result}")
        return 1
    failed = []
    print(f"review the upgrade test says: {summary(result)}")
    if not passed(result):
        failed.append("The upgrade test did not pass.")
    now, refused = built(git("rev-parse", "--show-toplevel"), result["cluster"])
    if refused and not result["new"]["local_change"]:
        failed.append(f"The test cluster does not build:\n{refused}")
    elif now and now != result["new"].get("build"):
        failed.append("What the package deploys changed after the test. Run it again.")
    records = added_records(args.base)
    for file in result["new"]["local_change"]:
        package = re.match(r"kix/packages/\w+/([^/]+)/", file)
        name = package[1] if package else file
        if not any(name in r for r in records):
            failed.append(
                f"The test needed a local change to {file}, and no change record "
                f"names {name}."
            )
    kinds = [tomllib.loads(r.split("+++")[1]).get("kind") for r in records]
    if of(result, "going back") is False and "silent" not in kinds:
        failed.append(
            "Going back fails, so users need a change record of the kind `silent` "
            "that says so."
        )
    changed = git("diff", "--name-only", args.base, "HEAD", "--", "kix/packages")
    for folder in sorted({"/".join(f.split("/")[:4]) for f in changed.splitlines()}):
        main = Path(folder, "default.nix")
        if not result["data"] and main.exists() and "dataVersion" in main.read_text():
            failed.append(
                f"{folder} has a `dataVersion`, and the test wrote no data. Add "
                f"clusters/test-{result['cluster']}.data.sh and run the test again."
            )
    if found := claims(args.base):
        print("review these sentences against the test:")
        print("\n".join(f"         {c}" for c in found[:20]))
    for text in failed:
        print(f"FAIL   {text}")
    return 1 if failed else 0


# --- read --------------------------------------------------------------------

NOT_DEPLOYED = re.compile(
    r"(^|/)(tests?|testdata|e2e|vendor|node_modules|\.github|examples?|hack|ci)/|_test\."
)
GROUPS = {
    "upgrade guides and notes": r"upgrad|breaking|changelog|release.?notes|migration.?guide",
    "definitions": r"(^|/)crds?(/|\b)|customresourcedefinition",
    "stored data": r"migrat|\.sql$|(^|/)schema",
    "deployment files": r"(^|/)(Dockerfile|Containerfile)|entrypoint|compose[^/]*\.ya?ml$"
    r"|(^|/)(charts?|helm|manifests?|deploy(ments?)?|install|kustomize|rbac)/",
    "settings": r"(config|settings?|options?|flags|values|defaults?)[^/]*"
    r"\.(go|rs|py|ts|js|java|cpp|h|ya?ml|toml|json|xml|properties|conf|ini)$",
}


def github(path):
    headers = {"Accept": "application/vnd.github+json"}
    if token := os.environ.get("GITHUB_TOKEN"):
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(
        f"https://api.github.com/repos/{path}", headers=headers
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def tag_prefix(args):
    """Return what stands before the version in the tag, such as v or n8n@."""
    for sign in "._-":
        if (version := args.new.replace(".", sign)) in args.tag:
            return args.tag[: args.tag.index(version)]
    sys.exit(f"the tag {args.tag} does not hold the version {args.new}")


def github_name(url):
    found = re.match(r"https://github\.com/([^/]+/[^/]+?)(\.git)?/?$", url)
    return found and found[1]


def show(title, lines, file, most=12, width=150):
    """Print the start of a list. The file holds all of it."""
    file.write_text("\n".join(lines) + "\n")
    print(f"\n## {title}: {len(lines)}, in {file.name}")
    for x in lines[:most]:
        print(f"- {x[:width]}")
    if len(lines) > most:
        print(f"- ... and {len(lines) - most} more")


def security_ids(notes, target):
    """Print the ids in {version: notes}, apart from those of another line.

    A project can release a fix on an older line after the target, as Grafana
    13.3.4 came after 13.4.0. Such notes say nothing about the target.
    """
    own, other = set(), set()
    for version, text in notes.items():
        same = numbers(version)[:2] == numbers(target)[:2]
        ids = re.findall(r"CVE-\d{4}-\d+|GHSA(?:-[0-9a-z]{4}){3}", text)
        (own if same else other).update(ids)
    print(f"Security ids in the notes: {', '.join(sorted(own)) or 'none'}")
    if other - own:
        print(
            f"ONLY IN THE NOTES OF AN OLDER LINE: {', '.join(sorted(other - own))}\n"
            f"{target} may lack these fixes. Name one in a change record only when "
            f"upstream's advisory or the code at {target} shows the fix."
        )
    return own


def fixed_in(advisory, old, new, ids=()):
    """Return the version that fixes an advisory, and whether it is in reach.

    `ids` holds what the target's notes call fixed: some projects publish an
    advisory without the version that fixes it.

    The answer is None for an advisory that says nothing about this update. A
    fix on an older line counts only when no version of the target's own line
    is named, since an older line can get its fix after the target came out.
    """
    if {advisory["ghsa_id"], advisory["cve_id"]} & set(ids):
        return new, True
    fixes = [
        numbers(v)
        for x in advisory["vulnerabilities"]
        for v in re.findall(r"\d+(?:\.\d+)+", x.get("patched_versions") or "")
    ]
    own = [f for f in fixes if f[:2] == new[:2]]
    if own:
        first = min(own)
        return (first, first <= new) if first > old else None
    reached = [f for f in fixes if old < f <= new]
    return (min(reached), True) if reached else None


def read_advisories(args, out):
    if not (repository := github_name(args.git)):
        return
    old, new = numbers(args.old), numbers(args.new)
    listed = github(f"{repository}/security-advisories?state=published&per_page=100")
    fixed, missing, texts = [], [], []
    for a in listed:
        if not (found := fixed_in(a, old, new, getattr(args, "ids", ()))):
            continue
        version, reached = ".".join(map(str, found[0])), found[1]
        text = a["description"] or ""
        ids = " ".join(filter(None, [a["ghsa_id"], a["cve_id"]]))
        line = f"{ids} {a['severity']}, fixed in {version}: {a['summary']}"
        if re.search(r"^#+ .*(workaround|mitigation)", text, re.I | re.M):
            line += " (has a part on workarounds)"
        (fixed if reached else missing).append(line)
        texts.append(f"# {line}\n\n{text}")
    file = out / "advisories.md"
    show("Upstream's advisories that this update fixes", fixed, file, 20, 220)
    if missing:
        show(f"Advisories that {args.new} does NOT fix", missing, file, 20, 220)
    file.write_text("\n\n".join(texts) + "\n")


def under_breaking(text):
    """Return the list items of `text` that stand under a heading on breaking changes."""
    found, inside = [], False
    for line in text.splitlines():
        if line.startswith("#"):
            inside = re.search(r"\bbreaking\b", line, re.I)
        elif inside and re.match(r"\s*[*-] ", line):
            found.append(line.strip(" *-\r"))
    return found


def changelogs(text):
    """Return the links in `text` to a changelog that is not a comparison of tags."""
    links = re.findall(r"https?://[^\s)>\]\"']*change-?log[^\s)>\]\"']*", text, re.I)
    return sorted({x for x in links if "/compare/" not in x})


def read_notes(args, out):
    if not (repository := github_name(args.git)):
        print("\nUpstream is not on GitHub. Look for its notes in the changed files.")
        return
    old, new = numbers(args.old), numbers(args.new)
    prefix = tag_prefix(args)
    releases = [
        r
        for page in (1, 2)
        for r in github(f"{repository}/releases?per_page=100&page={page}")
        if re.match(re.escape(prefix) + r"\d", r["tag_name"])
        and not r["prerelease"]
        and old < numbers(r["tag_name"].removeprefix(prefix)) <= new
    ]
    notes = "\n\n".join(f"# {r['tag_name']}\n\n{r['body'] or ''}" for r in releases)
    file = out / "notes.md"
    file.write_text(notes)
    print(
        f"\n## Notes of {len(releases)} release(s): {len(notes)} characters, in {file.name}"
    )
    versions = [r["tag_name"].removeprefix(prefix) for r in releases]
    texts = [r["body"] or "" for r in releases]
    args.ids = security_ids(dict(zip(versions, texts)), args.new)
    if links := changelogs(notes):
        print("The notes link to a changelog. Read it too:", *links[:5], sep="\n  ")
    strong = (
        r"break|remov|deprecat|migrat|default|require|rename|no longer|must|security"
    )
    items = [
        f"{version}: {x.strip(' *-\r')}"
        for version, text in zip(versions, texts)
        for x in text.splitlines()
        if re.search(strong, x, re.I) and not x.startswith("#")
    ]
    show("Lines that often matter", items, out / "notes-that-matter.txt", 20, 200)
    titles = []
    for page in range(1, 6):
        path = f"{repository}/compare/{args.old_tag}...{args.tag}"
        commits = github(f"{path}?per_page=100&page={page}").get("commits", [])
        titles += [
            f"{c['sha'][:9]} {c['commit']['message'].splitlines()[0]}" for c in commits
        ]
        if len(commits) < 100:
            break
    dull = re.compile(r"\w+ (chore|test|ci|docs?|build|merge)\b|.*\((deps|ci)\)", re.I)
    telling = re.compile(
        r"\w+ (\w+(\(.*?\))?!:|feat)|.*(break|remov|default|migrat)", re.I
    )
    marked = re.compile(r"\w+(\([^)]*\))?!:|\bbreaking\b", re.I)
    breaking = [f"{v}: {x}" for v, t in zip(versions, texts) for x in under_breaking(t)]
    breaking += [x for x in items + titles if marked.search(x) and x not in breaking]
    if breaking:
        show("MARKED breaking by upstream", breaking, out / "marked.txt", 25)
    titles.sort(key=lambda t: 2 if dull.match(t) else 0 if telling.match(t) else 1)
    show("Commits, dull ones last", titles, out / "commits.txt", most=6)


def read_files(args, out):
    repository = out / "upstream"
    if not repository.exists():
        git("init", "-q", "--bare", str(repository))
        git("remote", "add", "origin", args.git, cwd=repository)
    tags = [f"refs/tags/{t}:refs/tags/{t}" for t in (args.old_tag, args.tag)]
    git(
        "fetch",
        "-q",
        "--depth=1",
        "--filter=blob:none",
        "origin",
        *tags,
        cwd=repository,
    )
    between = [f"refs/tags/{args.old_tag}", f"refs/tags/{args.tag}"]
    names = git("diff", "--no-renames", "--name-only", *between, cwd=repository)
    names = [n for n in names.splitlines() if not NOT_DEPLOYED.search(n)]
    print("\nAny of upstream's files: git -C <the folder>/upstream show <tag>:<path>")
    for group, pattern in GROUPS.items():
        mine = [n for n in names if re.search(pattern, n, re.I)]
        names = [n for n in names if n not in set(mine)]
        file = out / f"{group.replace(' ', '-')}.diff"
        if not mine:
            print(f"\n## {group.capitalize()}: no changed file")
            continue
        some = ["--", *mine[:200]]
        file.write_text(git("diff", "--no-renames", *between, *some, cwd=repository))
        sizes = git(
            "diff", "--no-renames", "--numstat", *between, *some, cwd=repository
        )
        lines = [
            "{2} (+{0} -{1})".format(*x.split("\t", 2)) for x in sizes.splitlines()
        ]
        show(group.capitalize(), lines, out / f"{group.replace(' ', '-')}.txt", most=8)
        print(f"  The changes are in {file.name} ({file.stat().st_size} bytes).")
    show("Other changed files", names, out / "other-files.txt", most=5)


def fields(schema, path=""):
    """Return each field of a definition's schema with what limits it."""
    out = {}
    for name, value in (schema.get("properties") or {}).items():
        here = f"{path}.{name}"
        plain = {
            k: v
            for k, v in value.items()
            if k not in {"properties", "items", "additionalProperties", "description"}
        }
        out[here] = json.dumps(plain, sort_keys=True)
        out |= fields(value, here)
    for key, sign in (("items", "[]"), ("additionalProperties", "{}")):
        if isinstance(schema.get(key), dict):
            out |= fields(schema[key], path + sign)
    return out


# The first Kubernetes version that takes a new definition whose rules call
# these functions: one after the version that brought them, since a server
# compiles new rules as the version before it would. From `baseOpts` in
# staging/src/k8s.io/apiserver/pkg/cel/environment/base.go of Kubernetes.
RULE_FUNCTIONS = {
    r"(?<![\w.])(?:quantity|isQuantity)\(": 29,
    r"(?<![\w.])optional\.\w+\(|\.\?\w|\[\?": 29,
    r"(?<![\w.])sets\.\w+\(": 30,
    r"(?<![\w.])(?:ip|isIP|cidr|isCIDR|ip\.isCanonical)\(": 31,
    r"(?<![\w.])format\.\w+\(": 32,
    r"(?<![\w.])(?:semver|isSemver)\(": 34,
}


def rule_needs(schema, path=""):
    """Return {minor version: a field whose rule needs it} for a definition."""
    needs = {}
    if isinstance(schema, dict):
        for item in schema.get("x-kubernetes-validations") or []:
            rule = item.get("rule", "") if isinstance(item, dict) else ""
            # Text in quotes calls nothing.
            code = re.sub(r"'[^']*'|\"[^\"]*\"", "''", rule)
            for call, minor in RULE_FUNCTIONS.items():
                if re.search(call, code):
                    needs.setdefault(minor, f"{path or '.'}: {rule}")
        for key, value in schema.items():
            here = path if key in ("properties", "items") else f"{path}.{key}"
            needs = rule_needs(value, here) | needs
    return needs


def read_definitions(args, out):
    """Compare the vendored definitions with those of the new version."""
    package = Path(args.package)
    if not (package / "crds/sources.txt").exists():
        return
    folder = Path(tempfile.mkdtemp(prefix="upgrade-crds-"))
    git("worktree", "add", "-q", "--detach", "--force", str(folder), "HEAD")
    try:
        for source in (folder / package).glob("*/sources.txt"):
            source.write_text(source.read_text().replace(args.old, args.new))
        uv = ["uv"] if shutil.which("uv") else [*NIX, "shell", "nixpkgs#uv", "-c", "uv"]
        words = [*uv, "run", "--frozen", "scripts/vendor-crds.py", package.name]
        done = run(*words, cwd=folder, check=False)
        if done.returncode:
            print(f"\n## Definitions of the package\n{tail(done.stderr + done.stdout)}")
            return
        lines = []
        for part in ("crds", "rbac"):
            before = {
                f.name: json.loads(f.read_text())
                for f in (package / part).glob("*.json")
            }
            after = {
                f.name: json.loads(f.read_text())
                for f in (folder / package / part).glob("*.json")
            }
            for name in sorted(before.keys() | after.keys()):
                a, b = before.get(name), after.get(name)
                if a == b:
                    continue
                if a is None or b is None:
                    lines.append(
                        f"{'added' if a is None else 'REMOVED'}: {part}/{name}"
                    )
                elif part == "rbac":
                    lines.append(f"changed rules: rbac/{name}")
                else:
                    lines += changed_fields(name, a, b)
        lines.sort(key=lambda x: (x.startswith("added"), not x.startswith("NEEDS")))
        show("Changes in the package's definitions", lines, out / "crds.txt", most=20)
    finally:
        git("worktree", "remove", "--force", str(folder), check=False)


def changed_fields(name, a, b):
    def versions(crd):
        return {v["name"]: v for v in crd["spec"]["versions"]}

    lines, old, new = [], versions(a), versions(b)
    for v in sorted(old.keys() | new.keys()):
        if v not in old or v not in new:
            lines.append(f"{'added' if v in new else 'REMOVED'}: {name} version {v}")
            continue
        x, y = (fields(c[v]["schema"]["openAPIV3Schema"]) for c in (old, new))
        short = f"{name.removesuffix('.json')} {v}"
        lines += [f"REMOVED: {short} {p}" for p in x if p not in y]
        lines += [
            f"changed: {short} {p}: {x[p]} -> {y[p]}"
            for p in x
            if p in y and x[p] != y[p]
        ]
        # A new field's own fields say nothing more.
        fresh = [p for p in y if p not in x]
        before, after = (
            rule_needs(c[v]["schema"]["openAPIV3Schema"]) for c in (old, new)
        )
        if max(after, default=0) > max(before, default=0):
            lines.append(
                f"NEEDS Kubernetes 1.{max(after)} or later, older ones refuse the "
                f"definition: {short} {after[max(after)]}"
            )
        inside = tuple(f"{p}{sign}" for p in fresh for sign in ".[{")
        lines += [f"added: {short} {p}" for p in fresh if not p.startswith(inside)]
    return lines or [f"changed outside the fields: {name}"]


def read_package(args, out):
    package = Path(args.package)
    print("\n## To check again in the package")
    accepts = git(
        "grep", "-n", "accept", "--", f"{package}/*.nix", check=False
    ).splitlines()
    print(
        f"- {len(accepts)} line(s) with `accept`"
        + "".join(f"\n  {a[:140]}" for a in accepts[:8])
    )
    old = re.escape(args.old)
    history = (
        "changes",
        "CHANGELOG.md",
        "housekeeping",
        "discussions",
        "cli",
        "*/crds/*",
    )
    places = git(
        "grep",
        "-nP",
        rf"(?<![0-9.]){old}(?![0-9])",
        "--",
        ".",
        *(f":!{h}" for h in history),
        ":!docs/src/command-output",
        check=False,
    ).splitlines()
    show(
        f"Places that name {args.old}",
        [p[:200] for p in places],
        out / "old-version.txt",
    )


def old_tag(args):
    """Return upstream's tag of the old version, by the form of the new tag."""
    listed = git("ls-remote", "--tags", "--refs", args.git)
    tags = [x.split("refs/tags/")[1] for x in listed.splitlines()]
    for sign in "._-":
        old, new = (v.replace(".", sign) for v in (args.old, args.new))
        if new not in args.tag:
            continue
        start = args.tag[: args.tag.index(new)] + old
        same = args.tag.replace(new, old)
        if same in tags:
            return same
        for tag in tags:
            if re.fullmatch(re.escape(start) + r"([^0-9.].*)?", tag):
                return tag
    sys.exit(
        f"{args.git} has no tag for {args.old} like {args.tag}. Name it with --old-tag."
    )


def read(args):
    out = Path(
        args.out or f"{tempfile.gettempdir()}/upstream-{Path(args.package).name}"
    )
    out = out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    args.old_tag = args.old_tag or old_tag(args)
    print(f"# {Path(args.package).name}: {args.old} to {args.new}")
    print(f"The full texts are in {out}")
    failed = False
    for part in (
        read_notes,
        read_advisories,
        read_definitions,
        read_files,
        read_package,
    ):
        try:
            part(args, out)
        except (Exception, SystemExit) as error:
            print(f"\nNOT READ: {part.__name__[5:]}: {error}")
            failed = True
    return 1 if failed else 0


def wait(args):
    deadline = time.time() + 230
    while True:
        state = run("ps", "-o", "stat=", "-p", str(args.process), check=False).stdout
        if not state.strip() or state.startswith("Z"):
            print(f"Process {args.process} has ended.")
            break
        if time.time() > deadline:
            print(f"Process {args.process} still runs. Run the same command again.")
            break
        time.sleep(2)
    print(tail(Path(args.log).read_text(errors="replace"), 12))


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("read")
    for name in ("package", "old", "new"):
        p.add_argument(name)
    for name in ("--git", "--tag"):
        p.add_argument(name, required=True)
    for name in ("--old-tag", "--out"):
        p.add_argument(name)
    p = commands.add_parser("test")
    p.add_argument("cluster")
    p.add_argument("old")
    p.add_argument("--with", dest="patch")
    p.add_argument("--only-old", action="store_true")
    for name in ("--name", "--kubeconfig", "--out"):
        p.add_argument(name)
    p = commands.add_parser("risk")
    for name in ("old", "new"):
        p.add_argument(name)
    p.add_argument("folders", nargs="+")
    p = commands.add_parser("cannot-test")
    for name in ("commit", "folder"):
        p.add_argument(name)
    p = commands.add_parser("check")
    for name in ("base", "result"):
        p.add_argument(name)
    p = commands.add_parser("wait")
    p.add_argument("process", type=int)
    p.add_argument("log")
    args = parser.parse_args()
    if args.command == "read":
        return read(args)
    if args.command != "test":
        commands = {
            "risk": risk,
            "cannot-test": cannot_test,
            "check": check,
            "wait": wait,
        }
        return commands[args.command](args)
    test = Test(args)
    try:
        return test.run(args)
    finally:
        test.clean_up()


if __name__ == "__main__":
    sys.exit(main())
