#!/usr/bin/env python3
"""Recreate the commits base..HEAD on a new GitHub branch through the API.

    push-signed.py <owner/repo> <branch> <base-commit>
    push-signed.py --replace <owner/repo> <branch> <base-commit>

GitHub signs a commit that a GitHub App creates through the API, as long as
the request names no author and no committer, so the branch's commits show as
verified. A plain `git push` of the agent's commits would leave them unsigned.
The token comes from `GH_TOKEN`.

The script creates every commit first and the branch last, so the branch never
points at half of the work. With --replace, the branch already exists, such as
the head of an open pull request, and the script moves it to the new commits.

It refuses symbolic links and submodules. For each commit it checks that
GitHub's tree matches the local one, and that GitHub signed the commit.
"""

import base64
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

API = os.environ.get("GITHUB_API_URL", "https://api.github.com")
TOKEN = os.environ["GH_TOKEN"]

FILE_MODES = {"100644", "100755"}


def fail(message):
    print(f"push-signed: {message}", file=sys.stderr)
    sys.exit(1)


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True).stdout


def request(url, payload, method="POST"):
    req = urllib.request.Request(
        url,
        method=method,
        data=json.dumps(payload).encode(),
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Accept": "application/vnd.github+json",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as err:
        fail(f"{url} answered {err.code}: {err.read().decode(errors='replace')}")


def text_of(contents):
    """Return the contents as text, or None when they are not plain text."""
    try:
        text = contents.decode()
    except UnicodeDecodeError:
        return None
    return None if "\0" in text else text


def tree_entries(git_api, commit):
    """Return the tree entries that turn the commit's parent into it."""
    raw = git("diff-tree", "-r", "-z", "--no-renames", "--raw", f"{commit}^", commit)
    fields = raw.split(b"\0")
    entries = []
    for i in range(0, len(fields) - 1, 2):
        old_mode, mode, _, _, status = fields[i].lstrip(b":").decode().split(" ")
        path = fields[i + 1].decode()
        if status == "D":
            # A tree entry without an object deletes the path.
            entries.append(
                {"path": path, "mode": old_mode, "type": "blob", "sha": None}
            )
            continue
        if mode not in FILE_MODES:
            fail(f"{commit[:12]} has {path} with mode {mode}; only files can be pushed")
        entry = {"path": path, "mode": mode, "type": "blob"}
        contents = git("show", f"{commit}:{path}")
        text = text_of(contents)
        if text is not None:
            # GitHub limits how many requests a minute may create content, so
            # only a file that is not text gets a request of its own.
            entry["content"] = text
        else:
            encoded = base64.b64encode(contents).decode()
            blob = {"content": encoded, "encoding": "base64"}
            entry["sha"] = request(f"{git_api}/blobs", blob)["sha"]
        entries.append(entry)
    return entries


def main():
    args = sys.argv[1:]
    replace = args[:1] == ["--replace"]
    if replace:
        args = args[1:]
    if len(args) != 3:
        fail("usage: push-signed.py [--replace] <owner/repo> <branch> <base-commit>")
    repo, branch, base = args
    git_api = f"{API}/repos/{repo}/git"
    base = git("rev-parse", base).decode().strip()
    commits = (
        git("rev-list", "--reverse", "--no-merges", f"{base}..HEAD").decode().split()
    )
    if git("rev-list", "--merges", f"{base}..HEAD").strip():
        fail("the commits include a merge, which this script does not recreate")
    if not commits:
        fail(f"no commits after {base}")

    head, tree = base, git("rev-parse", f"{base}^{{tree}}").decode().strip()
    for commit in commits:
        entries = tree_entries(git_api, commit)
        if not entries:
            print(f"push-signed: skip {commit[:12]}, which changes no files")
            continue
        tree = request(f"{git_api}/trees", {"base_tree": tree, "tree": entries})["sha"]
        local_tree = git("rev-parse", f"{commit}^{{tree}}").decode().strip()
        if tree != local_tree:
            fail(
                f"GitHub's tree {tree} for {commit[:12]} differs from the local tree {local_tree}"
            )
        message = git("log", "-1", "--format=%B", commit).decode().strip()
        created = request(
            f"{git_api}/commits", {"message": message, "tree": tree, "parents": [head]}
        )
        if not created["verification"]["verified"]:
            fail(
                f"GitHub did not sign {commit[:12]}: {created['verification']['reason']}"
            )
        head = created["sha"]
        print(
            f"push-signed: {commit[:12]} -> {head[:12]} {message.partition(chr(10))[0]}"
        )

    if replace:
        request(f"{git_api}/refs/heads/{branch}", {"sha": head, "force": True}, "PATCH")
    else:
        # Fails when the branch exists, so a rerun never rewrites a branch a
        # person may have added to.
        request(f"{git_api}/refs", {"ref": f"refs/heads/{branch}", "sha": head})
    print(
        f"push-signed: {branch} is at {head}, with the same tree as the local commits"
    )


main()
