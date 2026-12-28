#!/usr/bin/env python3
"""Pick the bump pull requests for the combined pull request, and merge it.

    batch.py list [--push]  print what bump-batch.yml should build, as JSON
    batch.py merge  merge the combined pull request once its checks pass
    batch.py drop <number> <why>  close the pull request of one bump

Each bump has its own pull request, with the agent's report. Its checks run
once, and it is never rebased. The combined pull request on the branch
`bump/batch` carries every ready bump as one commit each, on top of main.
Its checks run once for all of them, and it merges as one. Merging it
closes the bump pull requests it carries. When its checks fail, the next
ones carry one bump each, and a bump that fails alone is closed.

A bump pull request is ready when the bump app opened it from a `bump/`
branch, it is not a draft, it has no `bump:hold` label, every commit on it
is from the bump app, its files are the ones that bump-agent.yml checked,
and every check on its head passed. Anyone who can label a pull request can
hold a bump back.

The token comes from `GH_TOKEN`, and the repository from
`GITHUB_REPOSITORY`. The script reads pull requests through the API and
runs none of their code.
"""

import datetime
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

API = os.environ.get("GITHUB_API_URL", "https://api.github.com")
TOKEN = os.environ["GH_TOKEN"]
REPO = os.environ["GITHUB_REPOSITORY"]
BOT = "kix-run-bump[bot]"
LABEL = "bump:hold"
# On the closed pull request of an update that could not merge.
FAILED = "bump:failed"
BATCH = "bump/batch"
# Checks that run on every bump. Their presence shows that the checks list
# is not read before the workflows have started. Each must be a job of a
# workflow that runs for a pull request changing only a package folder and
# a change record. The CLI tests are not one: cli-tests.yml skips package
# folders.
CORE_CHECKS = {"changelog", "change-kind", "lib-tests"}
PASSED = {"success", "skipped", "neutral"}
OUTAGE = datetime.timedelta(hours=3)
DIRS = re.compile(r"<!-- bump-dirs: ([^>]*) -->")
TARGET = re.compile(r"<!-- bump-target: (\S+) (\S+) -->")
# The Git tree that bump-agent.yml checked, and that the judge's verdict is
# about.
TREE = re.compile(r"<!-- bump-tree: ([0-9a-f]{40}) -->")
PRS = re.compile(r"<!-- bump-prs: ([^>]*) -->")


def api(method: str, path: str, body: dict | None = None, token: str = TOKEN):
    req = urllib.request.Request(
        f"{API}/repos/{REPO}/{path}",
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
        },
    )
    with urllib.request.urlopen(req) as resp:
        return json.loads(resp.read() or "null")


def only_bot_commits(number: int) -> bool:
    commits = api("GET", f"pulls/{number}/commits?per_page=100")
    return all((c.get("author") or {}).get("login") == BOT for c in commits)


def newest_runs(sha: str) -> tuple[list[dict], set[int]]:
    """Return the newest run of each workflow on a commit.

    Return also the check suites of the earlier runs. GitHub keeps their
    checks, such as those of a run that a change of the description
    cancelled, and they no longer count.
    """
    runs = api("GET", f"actions/runs?head_sha={sha}&per_page=100")["workflow_runs"]
    newest: dict[int, dict] = {}
    for run in sorted(runs, key=lambda r: r["id"]):
        newest[run["workflow_id"]] = run
    kept = {run["id"] for run in newest.values()}
    return list(newest.values()), {
        r["check_suite_id"] for r in runs if r["id"] not in kept
    }


def checks_state(sha: str) -> str:
    """Return "passed", "running" or "failed" for the checks on a commit."""
    checks = api("GET", f"commits/{sha}/check-runs?per_page=100")["check_runs"]
    _, replaced = newest_runs(sha)
    checks = [c for c in checks if c["check_suite"]["id"] not in replaced]
    if not CORE_CHECKS <= {c["name"] for c in checks}:
        return "running"
    if any(c["status"] != "completed" for c in checks):
        return "running"
    if any(c["conclusion"] not in PASSED for c in checks):
        return "failed"
    return "passed"


def ended_badly(run: dict) -> bool:
    return run["status"] == "completed" and run["conclusion"] not in PASSED


def rerun_failed(checks: list[dict], now: datetime.datetime, tries: int) -> str:
    """Run the failed checks among `checks` again, up to `tries` times in all.

    A check can fail because a download broke off, so its second run starts
    at once. A service can be down for longer, so the third one starts
    OUTAGE after the second. Return what happens now, or "" when each failed
    check had all its runs.
    """
    left = [r for r in checks if ended_badly(r) and r["run_attempt"] < tries]
    if not left:
        return ""
    again = [r for r in left if r["run_attempt"] < 2]
    if not again:
        ended = max(datetime.datetime.fromisoformat(r["updated_at"]) for r in left)
        if now - ended < OUTAGE:
            return "waits before its failed checks run a last time"
        again = left
    for run in again:
        api("POST", f"actions/runs/{run['id']}/rerun-failed-jobs")
    return "runs its failed checks again"


def main_checks(runs: list[dict], checks: list[dict], before=None) -> dict | None:
    """Return the run on main that says whether a failure is the update's own.

    `runs` lists the runs that pushes to main started, newest first. Of each
    workflow that is also in `checks`, the newest run counts, and with
    `before`, the newest one that started before that time. Return a run that
    failed, or else one that has not ended. Return None when all passed. A
    cancelled run says nothing, because a newer push replaced it.
    """
    wanted = {r["workflow_id"] for r in checks}
    newest: dict[int, dict] = {}
    for run in runs:
        if run["workflow_id"] not in wanted or run["conclusion"] == "cancelled":
            continue
        if before is None or run["created_at"] < before:
            newest.setdefault(run["workflow_id"], run)
    failed = [r for r in newest.values() if ended_badly(r)]
    running = [r for r in newest.values() if r["status"] != "completed"]
    return next(iter(failed + running), None)


def check_afresh(number: int) -> None:
    """Start all checks of an update again, on main as it is now.

    A second run of a check tests the same commits as the first, also when
    main was repaired meanwhile. A pull request that opens again is tested
    with the current main. GitHub starts no checks for what the workflow's
    own token does, so this needs the bump app's.

    Nothing lists a pull request that stays closed here, so a failed opening
    is tried again.
    """
    token = os.environ["APP_TOKEN"]
    api("PATCH", f"pulls/{number}", {"state": "closed"}, token)
    for wait in (5, 15, 45, 0):
        try:
            api("PATCH", f"pulls/{number}", {"state": "open"}, token)
            return
        except OSError:
            if not wait:
                raise
            time.sleep(wait)


def drop(number: int, why: str, afresh: bool = False) -> None:
    """Close an update's pull request, so that the next release can start one.

    Its branch stays. bump-chain.yml lists the package by the label. With
    `afresh`, the comment says how to run the checks again on a later main.
    """
    api("POST", f"issues/{number}/labels", {"labels": [FAILED]})
    body = f"{why} The package keeps its version until upstream's next release."
    if afresh:
        body += (
            " To try this update again before that, open this pull request again: "
            f"`gh pr reopen {number} --repo {REPO}`. All its checks then run on "
            "main as it is at that time."
        )
    api("POST", f"issues/{number}/comments", {"body": body})
    api("PATCH", f"pulls/{number}", {"state": "closed"})


def split(batch: dict) -> None:
    """Close a combined pull request whose checks failed.

    Each update passed its checks on its own, so one of them breaks another,
    or main changed under it. The next combined pull requests carry one
    update each (`alone`). An update that fails there too is closed.
    """
    numbers = included(batch)
    path = f"{batch['number']}"
    if len(numbers) > 1:
        body = "A check failed, so this does not merge. The next combined pull requests carry one update each, which shows the one that fails."
    else:
        body = "A check failed, so this does not merge."
        for n in numbers:
            why = f"Its checks failed on top of main, in #{batch['number']}."
            drop(n, why, afresh=True)
    api("POST", f"issues/{path}/comments", {"body": body})
    api("PATCH", f"pulls/{path}", {"state": "closed"})


def alone() -> set[int]:
    """Return the updates that were in a combined pull request that failed."""
    owner = REPO.split("/")[0]
    query = f"pulls?state=closed&head={owner}:{BATCH}&per_page=30"
    failed = [included(pr) for pr in api("GET", query) if not pr["merged_at"]]
    return {n for numbers in failed if len(numbers) > 1 for n in numbers}


def bot_prs() -> list[dict]:
    return [
        pr
        for pr in api("GET", "pulls?state=open&per_page=100")
        if pr["user"]["login"] == BOT and pr["head"]["ref"].startswith("bump/")
    ]


def batch_pr(prs: list[dict]) -> dict | None:
    return next((pr for pr in prs if pr["head"]["ref"] == BATCH), None)


def is_candidate(pr: dict) -> bool:
    """Return whether an open pull request is one update that no one holds back."""
    return not (
        pr["head"]["ref"] == BATCH
        or pr["draft"]
        or any(label["name"] == LABEL for label in pr["labels"])
        or not DIRS.search(pr["body"] or "")
        or not TARGET.search(pr["body"] or "")
    )


def same_tree(pr: dict) -> bool:
    """Return whether a bump still has the files that bump-agent.yml checked."""
    m = TREE.search(pr["body"] or "")
    commit = api("GET", f"commits/{pr['head']['sha']}")
    return bool(m) and commit["commit"]["tree"]["sha"] == m[1]


def included(pr: dict) -> list[int]:
    m = PRS.search(pr["body"] or "")
    return [int(n) for n in m.group(1).split()] if m else []


def list_batch(push: bool) -> dict:
    """Return the bumps to build into the combined pull request.

    After a push to main, only an open combined pull request is built
    again. bump-chain.yml or a person starts a new one, so that the bumps
    of one day go into one.
    """
    prs = bot_prs()
    batch = batch_pr(prs)
    main = api("GET", "commits/main")["sha"]
    ready = []
    for pr in prs:
        if not is_candidate(pr):
            continue
        number = pr["number"]
        dirs = DIRS.search(pr["body"])
        target = TARGET.search(pr["body"])
        if checks_state(pr["head"]["sha"]) != "passed":
            print(f"#{number}: checks have not passed", file=sys.stderr)
            continue
        if not same_tree(pr):
            print(f"#{number}: changed since it was checked", file=sys.stderr)
            continue
        if not only_bot_commits(number):
            print(f"#{number}: has commits from a person", file=sys.stderr)
            continue
        ready.append(
            {
                "number": number,
                "branch": pr["head"]["ref"],
                "head": pr["head"]["sha"],
                "dirs": dirs.group(1),
                "package": target.group(1),
                "target": target.group(2),
            }
        )
    ready.sort(key=lambda e: e["number"])
    if single := alone() & {e["number"] for e in ready}:
        ready = [e for e in ready if e["number"] == min(single)]
    numbers = [e["number"] for e in ready]
    rebuild = bool(ready) and not (push and not batch)
    if batch:
        labelled = any(label["name"] == LABEL for label in batch["labels"])
        behind = api("GET", f"compare/main...{batch['head']['sha']}")["behind_by"]
        if labelled:
            print(f"#{batch['number']}: waits for a person", file=sys.stderr)
            rebuild = False
        elif numbers == included(batch) and behind == 0:
            rebuild = False
    return {
        "main": main,
        "rebuild": rebuild,
        "prs": ready,
        "batch": batch["number"] if batch else None,
    }


def merge() -> int:
    batch = batch_pr(bot_prs())
    if not batch:
        print("no combined pull request is open")
        return 0
    number = batch["number"]
    if batch["draft"] or any(label["name"] == LABEL for label in batch["labels"]):
        print(f"#{number}: waits for a person")
        return 0
    if not only_bot_commits(number):
        print(f"#{number}: has commits from a person, who merges it")
        return 0
    head = batch["head"]["sha"]
    if api("GET", f"compare/main...{head}")["behind_by"] > 0:
        print(f"#{number}: behind main, bump-batch.yml builds it again")
        return 0
    state = checks_state(head)
    if state == "running":
        print(f"#{number}: checks still running")
        return 0
    if state == "failed":
        print(f"#{number}: checks failed, bump-chain.yml takes it apart")
        return 0
    try:
        api("PUT", f"pulls/{number}/merge", {"merge_method": "merge", "sha": head})
    except urllib.error.HTTPError as e:
        # 405 or 409: main or the branch moved since the checks ran.
        print(f"#{number}: not merged, {e.code} {e.read().decode()[:200]}")
        return 0
    print(f"#{number}: merged")
    for n in included(batch):
        pr = api("GET", f"pulls/{n}")
        if pr["state"] != "open":
            continue
        api("POST", f"issues/{n}/comments", {"body": f"Merged as part of #{number}."})
        api("PATCH", f"pulls/{n}", {"state": "closed"})
        try:
            api("DELETE", f"git/refs/heads/{pr['head']['ref']}")
        except urllib.error.HTTPError:
            pass
        print(f"#{n}: closed")
    api("DELETE", f"git/refs/heads/{BATCH}")
    return 0


def main() -> int:
    if sys.argv[1:2] == ["list"] and sys.argv[2:] in ([], ["--push"]):
        print(json.dumps(list_batch(sys.argv[2:] == ["--push"])))
        return 0
    if sys.argv[1:] == ["merge"]:
        return merge()
    if sys.argv[1:2] == ["drop"] and len(sys.argv) == 4:
        drop(int(sys.argv[2]), sys.argv[3])
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
