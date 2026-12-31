#!/usr/bin/env python3
"""Take the next step of the daily package updates.

Usage: chain.py [--dry-run]

The updates of one day go through a chain of workflows:

    bump-detect.yml  finds new upstream releases and new builds of pinned images, and
                     starts a run for each
    bump-agent.yml   makes one update and opens a pull request
    bump-rebuilt.yml moves one package to new builds of the images it pins,
                     and opens a pull request
    bump-batch.yml   builds the pull requests that are ready into one
    bump-merge.yml   merges it once its checks pass
    nightly.yml      publishes main

Once a week, bump-weekly.yml adds a pull request with the images and programs
that Kix itself pins.

bump-chain.yml runs this script each time one of them ends, and once an hour
in case an event was lost. The script reads what is running and which pull
requests are open, and starts the batch or the nightly when it is time. It
keeps no state of its own, so running it once too often changes nothing.

It also keeps one issue that lists what went wrong and needs a look, and
closes it when nothing on the list is true any more.

An agent or a check that takes too long holds the others back for LONGEST
at most. What it was working on goes into the next batch.

It needs GH_TOKEN and GITHUB_REPOSITORY, and APP_TOKEN, a token of the bump
app, to run the checks of an update again on a newer main.
"""

import datetime
import json
import os
import sys
from dataclasses import dataclass, field

import batch
import detect
import runtime_programs

LONGEST = datetime.timedelta(hours=3)
# A batch that cannot be built must not be started again for ever.
BATCH_TRIES = 2
# bump-detect.yml gives a run that starts nothing this title.
LIST_ONLY = "Bump detect (list only)"
ISSUE = "Package updates need attention"
ASSIGNEES = [a for a in os.environ.get("ASSIGNEES", "").split(",") if a]
# A version that failed every try stays on the list for this long. The next
# upstream release starts again without anyone's help.
REMEMBER = datetime.timedelta(days=30)


@dataclass
class State:
    """What the chain has done and what is still running."""

    now: datetime.datetime
    # When the last Bump detect run that could start updates began, and
    # whether it still runs.
    detected: datetime.datetime | None = None
    detecting: bool = False
    agents: int = 0
    # The open update pull requests, by the state of their checks.
    checking: list[int] = field(default_factory=list)
    ready: list[int] = field(default_factory=list)
    # The combined pull request: None, "waiting", or "stopped" when someone
    # holds it.
    combined: str | None = None
    combined_since: datetime.datetime | None = None
    combined_has: list[int] = field(default_factory=list)
    batching: bool = False
    failed_batches: int = 0
    # When the last combined pull request merged and the last nightly began.
    merged: datetime.datetime | None = None
    nightly: datetime.datetime | None = None
    publishing: bool = False


def next_step(s):
    """Return ("wait" | "batch" | "nightly" | "done", the reason)."""

    def late(since):
        return since is None or s.now - since > LONGEST

    if s.detecting and not late(s.detected):
        return "wait", "Bump detect is still looking for new releases"
    if s.batching:
        return "wait", "Bump batch is building the combined pull request"
    if s.combined == "waiting" and not late(s.combined_since):
        return "wait", "the combined pull request waits for its checks"
    busy = s.agents or s.checking
    if busy and not late(s.detected):
        return "wait", (
            f"{s.agents} agent(s) and the checks of "
            f"{len(s.checking)} pull request(s) are still running"
        )
    fresh = sorted(set(s.ready) - set(s.combined_has))
    if fresh and s.combined != "stopped" and s.failed_batches < BATCH_TRIES:
        return "batch", "ready: " + ", ".join(f"#{n}" for n in fresh)
    newest = max((t for t in (s.detected, s.merged) if t), default=None)
    if newest is None or (s.nightly and s.nightly > newest):
        return "done", "the last nightly already has everything"
    if s.publishing:
        return "wait", "an earlier nightly is still being built"
    return "nightly", "no update is left to wait for"


def problems(s, detects, agents, nightlies, weekly=(), reason=detect.reason):
    """Return what went wrong, one line of Markdown for each problem.

    Each argument after `s` lists workflow runs, newest first. Only the
    newest run of a workflow, or of a package, says how things are now.
    """

    def ended_badly(run):
        return run["status"] == "completed" and run["conclusion"] in detect.FAILED

    out = []
    if detects and ended_badly(detects[0]):
        out.append(
            f"Bump detect could not check every package. [Its run]({detects[0]['html_url']}) "
            "names the packages and the errors."
        )
    seen = set()
    for run in agents:
        m = detect.TITLE.match(run["display_title"])
        if not m or m[1] in seen:
            continue
        seen.add(m[1])
        if not ended_badly(run) or s.now - when(run["created_at"]) > REMEMBER:
            continue
        name = f"`{m[1]}` was not updated to {m[2]}"
        why = reason(run["id"])
        if why == "refused":
            out.append(
                f"{name}, because the Claude API refused to serve the agent. "
                f"[The run]({run['html_url']}) has the API's message. The next daily "
                "check starts this update again."
            )
        elif why == "untested":
            # Each daily check starts such a run again while the build is due.
            if s.detected and when(run["created_at"]) < s.detected:
                continue
            out.append(
                f"{name}, because no test in the repository can say whether the new "
                f"build works. [The run]({run['html_url']}) names what is missing. The "
                "next daily check tries again."
            )
        elif why == "stays":
            out.append(
                f"{name}, because an agent decided against that version. "
                f"[The run]({run['html_url']}) says why. The next upstream release "
                "starts a new update."
            )
        elif int(m[3] or 1) >= detect.TRIES:
            out.append(
                f"{name}. {detect.TRIES} tries failed, and [the last run]({run['html_url']}) "
                "says why. The next upstream release starts a new update."
            )
    if s.combined == "stopped":
        out.append(
            f"The combined pull request does not merge while it has the label "
            f"`{batch.LABEL}`."
        )
    if s.failed_batches >= BATCH_TRIES:
        out.append(
            f"Bump batch failed {s.failed_batches} times since the last check for new "
            "releases, so the updates that are ready did not merge."
        )
    if nightlies and ended_badly(nightlies[0]):
        out.append(
            f"The last nightly was not published. [Its run]({nightlies[0]['html_url']}) says why."
        )
    if weekly and ended_badly(weekly[0]):
        out.append(
            "The images and programs that Kix pins were not updated. "
            f"[The run]({weekly[0]['html_url']}) says why. The next one is a week later."
        )
    return out


def new_programs():
    """Return a line for each version of Helm or sops that nothing updates Kix to."""
    helm = json.loads(runtime_programs.HELM.read_text())
    sops = json.loads(runtime_programs.RELEASES.read_text())["sops"]["version"]
    return [
        f"Helm {v} is out, and nothing updates Kix to it by itself, because a new minor "
        "version can change what charts render. Raise it in "
        f"`{runtime_programs.HELM}` and `{runtime_programs.PROGRAMS}`, and compare what "
        "the test clusters render before and after."
        for v in runtime_programs.left_out(
            runtime_programs.tags("helm/helm"), [h["version"] for h in helm.values()], 2
        )
    ] + [
        f"sops {v} is out, and nothing updates Kix to it by itself, because sops decrypts "
        f"every secret of a deploy. Raise it in `{runtime_programs.RELEASES}` and "
        f"`{runtime_programs.PROGRAMS}`, and check that it decrypts the files in "
        "`clusters/dev-secrets/`."
        for v in runtime_programs.left_out(
            runtime_programs.tags("getsops/sops"), [sops], 1
        )
    ]


def dropped(s, closed, agents):
    """Return a line for each update that was closed because it cannot merge."""
    newest = {}
    for run in agents:
        if m := detect.TITLE.match(run["display_title"]):
            newest.setdefault(m[1], m[2])
    out = []
    for pr in closed:
        m = batch.TARGET.search(pr["body"] or "")
        if not m or not any(x["name"] == batch.FAILED for x in pr["labels"]):
            continue
        if newest.get(m[1], m[2]) != m[2] or s.now - when(pr["closed_at"]) > REMEMBER:
            continue
        out.append(
            f"`{m[1]}` was not updated to {m[2]}, because its checks failed. "
            f"The last comment on #{pr['number']} says where. The next upstream "
            "release starts a new update."
        )
    return out


def report(found):
    """Open, change, or close the issue so that it lists the problems in `found`."""
    query = "issues?state=open&creator=github-actions%5Bbot%5D&per_page=100"
    issue = next((i for i in batch.api("GET", query) if i["title"] == ISSUE), None)
    if not found:
        if issue:
            path = f"issues/{issue['number']}"
            batch.api("POST", f"{path}/comments", {"body": "Every problem is gone."})
            batch.api("PATCH", path, {"state": "closed"})
        return
    lines = [f"- {line}" for line in found]
    body = "\n".join(
        [
            "The daily package updates ran into these problems. They hold back only "
            "the updates they name.",
            "",
            *lines,
            "",
            "The workflow Bump chain keeps this list up to date, and closes the issue "
            "when the list is empty.",
        ]
    )
    if not issue:
        new = {"title": ISSUE, "body": body, "assignees": ASSIGNEES}
        batch.api("POST", "issues", new)
    elif issue["body"] != body:
        added = [line for line in lines if line not in (issue["body"] or "")]
        batch.api("PATCH", f"issues/{issue['number']}", {"body": body})
        if added:
            text = "New on the list:\n\n" + "\n".join(added)
            batch.api("POST", f"issues/{issue['number']}/comments", {"body": text})


def take_apart(failed, now):
    """Act on the pull requests whose checks failed.

    Nothing is closed while main's own checks fail or still run, because
    then the failure may not be the update's. Return whether anything
    changed, and a line of Markdown for each check that fails on main.
    """
    changed, broken = False, {}
    query = "actions/runs?branch=main&event=push&per_page=100"
    pushes = batch.api("GET", query)["workflow_runs"] if failed else []
    for pr in failed:
        number = pr["number"]
        checks, _ = batch.newest_runs(pr["head"]["sha"])
        combined = pr["head"]["ref"] == batch.BATCH
        on_main = batch.main_checks(pushes, checks)
        if on_main and batch.ended_badly(on_main):
            broken[on_main["workflow_id"]] = (
                f"Main's own checks fail: [{on_main['name']}]({on_main['html_url']}). "
                "Until they pass, no update is closed because of a failed check."
            )
            print(f"#{number}: stays open, because main's own checks fail")
            continue
        # A combined pull request is built again by each push to main.
        started = min(r["created_at"] for r in checks if batch.ended_badly(r))
        then = batch.main_checks(pushes, checks, before=started)
        if not combined and then and batch.ended_badly(then):
            if on_main is None:
                batch.check_afresh(number)
                changed = True
            print(f"#{number}: was tested on a broken main, and is tested again")
            continue
        # Updates that failed together get their next runs one by one.
        tries = 2 if combined and len(batch.included(pr)) > 1 else 3
        if doing := batch.rerun_failed(checks, now, tries):
            print(f"#{number}: {doing}")
            changed = True
        elif on_main:
            print(f"#{number}: waits, because main's own checks still run")
        elif combined:
            batch.split(pr)
            print(f"#{number}: closed, and its updates go one by one")
            changed = True
        else:
            batch.drop(number, "A check failed each time it ran.", afresh=True)
            print(f"#{number}: closed")
            changed = True
    return changed, list(broken.values())


def when(text):
    return datetime.datetime.fromisoformat(text) if text else None


def runs(workflow, query=""):
    path = f"actions/workflows/{workflow}/runs?per_page=50{query}"
    return batch.api("GET", path)["workflow_runs"]


def read():
    """Read the state from GitHub.

    Return it, what went wrong, and the pull requests whose checks failed.
    """
    s = State(now=datetime.datetime.now(datetime.UTC))
    detects = [r for r in runs("bump-detect.yml") if r["display_title"] != LIST_ONLY]
    if detects:
        s.detected = when(detects[0]["created_at"])
        s.detecting = detect.state(detects[0]) in detect.RUNNING
    # The names of the two never clash (`detect.running_folders`).
    agents = runs(detect.WORKFLOW) + runs(detect.REBUILT)
    agents.sort(key=lambda r: r["id"], reverse=True)
    s.agents = sum(detect.state(r) in detect.RUNNING for r in agents)
    batches = runs("bump-batch.yml")
    s.batching = any(detect.state(r) in detect.RUNNING for r in batches)
    s.failed_batches = sum(
        r["conclusion"] in {"failure", "timed_out"}
        and s.detected is not None
        and when(r["created_at"]) > s.detected
        for r in batches
    )

    failed = []
    prs = batch.bot_prs()
    if combined := batch.batch_pr(prs):
        held = any(label["name"] == batch.LABEL for label in combined["labels"])
        s.combined = "stopped" if held else "waiting"
        s.combined_since = when(combined["created_at"])
        s.combined_has = batch.included(combined)
        if not held and batch.checks_state(combined["head"]["sha"]) == "failed":
            failed.append(combined)
    for pr in prs:
        if not batch.is_candidate(pr):
            continue
        state = batch.checks_state(pr["head"]["sha"])
        if state == "running":
            s.checking.append(pr["number"])
        elif state == "failed":
            failed.append(pr)
        elif batch.only_bot_commits(pr["number"]):
            s.ready.append(pr["number"])

    closed = batch.api(
        "GET", "pulls?state=closed&base=main&sort=updated&direction=desc&per_page=50"
    )
    merged = [
        when(pr["merged_at"])
        for pr in closed
        if pr["merged_at"] and pr["head"]["ref"] == batch.BATCH
    ]
    s.merged = max(merged, default=None)
    nightlies = [
        r for r in runs("nightly.yml", "&branch=main") if r["event"] != "pull_request"
    ]
    if nightlies:
        s.nightly = when(nightlies[0]["created_at"])
        s.publishing = detect.state(nightlies[0]) in detect.RUNNING
    builds = runs("cli-tests.yml", "&branch=nightly")
    s.publishing = s.publishing or any(
        detect.state(r) in detect.RUNNING for r in builds
    )
    weekly = runs("bump-weekly.yml")
    found = problems(s, detects, agents, builds, weekly) + dropped(s, closed, agents)
    found += new_programs()
    return s, found, failed


def main():
    dry_run = sys.argv[1:] == ["--dry-run"]
    if sys.argv[1:] and not dry_run:
        print(__doc__, file=sys.stderr)
        return 2
    state, found, failed = read()
    if failed and not dry_run:
        changed, broken = take_apart(failed, state.now)
        if changed:
            state, found, _ = read()
        found += broken
    step, why = next_step(state)
    print(f"{step}: {why}")
    for line in found:
        print(f"problem: {line}")
    if not dry_run:
        report(found)
    workflow = {"batch": "bump-batch.yml", "nightly": "nightly.yml"}.get(step)
    if workflow and not dry_run:
        batch.api("POST", f"actions/workflows/{workflow}/dispatches", {"ref": "main"})
        print(f"Started {workflow}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
