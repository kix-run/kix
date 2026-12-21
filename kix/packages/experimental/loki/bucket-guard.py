#!/usr/bin/env python3
"""Refuse to start Loki when `bucketFrom` or `tenants.enabled` would hide
logs it has stored.

The loki package runs this as an init container when the instance has an
s3Bucket dependency, and loki-microservices runs it on its compactor. Nix
cannot see what the claim holds, so the checks that need it run here,
before Loki starts. Days are UTC days, and a day
"has begun" from its first second.

  1. No filesystem index table holds a day on or after BUCKET_FROM. Loki
     reads those days from the bucket, so the logs under such a table would
     no longer be found. Only the filesystem store writes under
     `chunks/index/`. At the first start with a bucket nothing has reached
     the bucket yet, so tables anywhere on the claim count, including those
     Loki built and had not yet uploaded.
  2. A change of BUCKET_FROM moves no logs out of reach:
     - both the recorded date and the new one still to come: accepted;
     - the new date has begun and the recorded one has not: refused, since
       today's filesystem logs may not be in a table yet;
     - the recorded date has begun and the new one is later: the bucket
       holds the days between them, so this is refused, unless the
       filesystem store holds tables from the recorded day on. Those mean
       the bucket was removed and added again, and Loki wrote to the claim
       in between; check 1 has then already put the new date after them;
     - the recorded date has begun and the new one is earlier: check 1 has
       found no filesystem logs from the new date on, and the bucket holds
       none before the recorded date, so it is accepted.

  3. With NO_FILESYSTEM_PERIOD set, the claim holds no filesystem index
     table for any day. The instance then reads every day from the bucket,
     as when it takes over a bucket another Loki wrote, so logs a claim
     already holds would no longer be found.
  4. TENANTS_ENABLED is the setting recorded in TENANTS_FILE. Loki stores
     every line under the tenant `fake` with tenants off, and under the
     tenant a request names with them on, so a change hides the logs
     stored so far. A claim with no record accepts either setting.

The script records BUCKET_FROM in MARKER_FILE, and TENANTS_ENABLED in
TENANTS_FILE, whenever it lets Loki start.

Environment, set by the package:
  BUCKET_FROM   the instance's bucketFrom, YYYY-MM-DD
  DATA_DIR      the claim's mount path, such as /var/loki
  MARKER_FILE   where the recorded date lives, inside DATA_DIR
  NO_FILESYSTEM_PERIOD
                set when the schema has no filesystem period
  TENANTS_ENABLED
                the instance's tenants.enabled, "true" or "false"
  TENANTS_FILE  where the recorded tenants.enabled lives, inside DATA_DIR

Loki names a 24h index table `index_<days since 1970-01-01>` with the
package's `index_` prefix, which the package locks. It writes the
filesystem store's tables under `chunks/index/` and builds tables in other
directories before it uploads them.

Exit status: 0 when Loki may start, 1 when it may not.
"""

from __future__ import annotations

import datetime
import os
import re
import sys

TABLE = re.compile(r"index_([0-9]+)")
EPOCH = datetime.date(1970, 1, 1)


def day_number(date: datetime.date) -> int:
    return (date - EPOCH).days


def tables_under(root_dir: str) -> dict[int, str]:
    """Return the index table directories under root_dir that hold a file,
    by day number.

    A query makes Loki create an empty table directory in its cache for
    each day it reads, so an empty directory says nothing about logs.
    """
    tables: dict[int, str] = {}
    for root, dirs, _files in os.walk(root_dir):
        for name in dirs:
            match = TABLE.fullmatch(name)
            path = os.path.join(root, name)
            if match and any(files for _, _, files in os.walk(path)):
                tables.setdefault(int(match.group(1)), path)
    return tables


# How to reach the claim while Loki's pod is stuck. A ReadWriteOnce claim
# can be mounted beside this pod only on the same node. A ReadWriteOncePod
# claim, which a one-replica Loki may take as deps.storage, cannot be
# mounted beside it at all.
from_claim = (
    "from a temporary pod on this pod's node that mounts this pod's "
    "PersistentVolumeClaim"
)
read_write_once_pod = (
    " If the claim is ReadWriteOncePod, no other pod can mount it while this "
    "pod exists: delete Loki's StatefulSet first, and deploy again afterwards."
)


def file_on_claim(path: str) -> str:
    """Name a file under DATA_DIR by its place on the claim."""
    rel = os.path.relpath(path, os.environ["DATA_DIR"])
    return f"the file {rel} at the claim's root ({path} in this pod)"


def bucket_from_choice(
    after: datetime.date,
    recorded: datetime.date | None,
    today: datetime.date,
    filesystem: dict[int, str],
) -> str:
    """The days bucketFrom may take after the newest filesystem table, `after`,
    that check 2 accepts too."""
    if recorded is not None and recorded > today:
        return f"{max(after, today + datetime.timedelta(days=1))} or later"
    if (
        recorded is not None
        and after <= recorded
        and not any(d >= day_number(recorded) for d in filesystem)
    ):
        return (
            str(recorded) if after == recorded else f"a day from {after} to {recorded}"
        )
    return f"{after} or later"


def refuse(message: str) -> int:
    print(f"bucket-guard: {message}", file=sys.stderr)
    return 1


def write_record(path: str, value: str) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(f"{value}\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def tenants_problem(enabled: str, tenants_file: str) -> str | None:
    """Return why Loki may not start with tenants.enabled `enabled`, or None."""
    if not os.path.exists(tenants_file):
        return None
    with open(tenants_file, encoding="utf-8") as f:
        recorded = f.read().strip()
    if recorded not in ("true", "false"):
        return (
            f"{tenants_file} should hold the tenants.enabled this claim last ran "
            f"with, true or false, but holds {recorded!r}. Fix: {from_claim}, delete "
            f"{file_on_claim(tenants_file)}, deploy with the tenants.enabled the "
            f"instance ran with, and delete this pod.{read_write_once_pod}"
        )
    if recorded == enabled:
        return None
    if recorded == "false":
        stored = (
            'Loki stored the logs so far under the tenant "fake", which it uses '
            "while tenants are off. With tenants on, a query finds them only when "
            'it names the tenant "fake".'
        )
    else:
        stored = (
            "Loki stored the logs so far under the tenant each request named. "
            'With tenants off, Loki reads only the tenant "fake" and finds none '
            "of them."
        )
    return (
        f"tenants.enabled changed from {recorded} to {enabled}. {stored} Fix: set "
        f"tenants.enabled back to {recorded}, deploy, and delete this pod. To change "
        f"it anyway, {from_claim}, "
        f"delete {file_on_claim(tenants_file)}, then delete this pod. With several "
        f"pods, do the same for each pod that stops here.{read_write_once_pod}"
    )


def main(today: datetime.date | None = None) -> int:
    bucket_from = datetime.date.fromisoformat(os.environ["BUCKET_FROM"])
    data_dir = os.environ["DATA_DIR"]
    marker_file = os.environ["MARKER_FILE"]
    tenants_enabled = os.environ["TENANTS_ENABLED"]
    tenants_file = os.environ["TENANTS_FILE"]
    if today is None:
        today = datetime.datetime.now(datetime.timezone.utc).date()

    print(f"bucket-guard: bucketFrom {bucket_from}, today {today} (UTC)")

    # Check 4: tenants.enabled as the claim's Loki ran it.
    problem = tenants_problem(tenants_enabled, tenants_file)
    if problem:
        return refuse(problem)

    recorded = None
    if os.path.exists(marker_file):
        with open(marker_file, encoding="utf-8") as f:
            text = f.read().strip()
        try:
            recorded = datetime.date.fromisoformat(text)
        except ValueError:
            return refuse(
                f"{marker_file} should hold the bucketFrom this claim last ran with, "
                f"but holds {text!r}. Fix: {from_claim}, write the bucketFrom this "
                "instance ran with (YYYY-MM-DD, its value in the cluster definition "
                f"before this deploy) into {file_on_claim(marker_file)}, and delete "
                f"this pod.{read_write_once_pod}"
            )
        print(f"bucket-guard: the claim records bucketFrom {recorded}")

    if recorded is None:
        filesystem = tables_under(data_dir)
    else:
        filesystem = tables_under(os.path.join(data_dir, "chunks", "index"))

    # Check 3: without a filesystem period, no filesystem logs at all.
    if os.environ.get("NO_FILESYSTEM_PERIOD") and filesystem:
        oldest = min(filesystem)
        after = EPOCH + datetime.timedelta(days=max(filesystem) + 1)
        choice = bucket_from_choice(after, recorded, today, filesystem)
        return refuse(
            f"the claim holds filesystem index from "
            f"{EPOCH + datetime.timedelta(days=oldest)} ({filesystem[oldest]}), and "
            "the schema has no filesystem period, so Loki would read every day from "
            "the bucket and miss those logs. Fix: to keep reading them with the loki "
            'package, run one replica (availability = "none") and set bucketFrom to '
            f"{choice}, so that the schema keeps the package's filesystem period. If "
            "settings.schema_config.configs lists the periods, restate that period "
            "there too. Deploy, and delete this pod."
        )

    # Check 1: no filesystem logs on or after the new date.
    late = [d for d in filesystem if d >= day_number(bucket_from)]
    if late:
        newest = max(late)
        after = EPOCH + datetime.timedelta(days=newest + 1)
        choice = bucket_from_choice(after, recorded, today, filesystem)
        return refuse(
            f"the claim holds filesystem index for "
            f"{EPOCH + datetime.timedelta(days=newest)} ({filesystem[newest]}), on or "
            f"after bucketFrom {bucket_from}. Loki would read that day from the bucket "
            f"and miss those logs. Fix: set bucketFrom to {choice}, so that the bucket "
            "starts after the newest filesystem table. Deploy, and delete this pod."
        )

    # Check 2: a changed date moves no logs out of reach.
    if recorded is not None and recorded != bucket_from:
        recorded_begun = recorded <= today
        new_begun = bucket_from <= today
        if not recorded_begun and new_begun:
            return refuse(
                f"bucketFrom changed from {recorded}, which has not begun, to "
                f"{bucket_from}, which has. Loki stored the logs since {bucket_from} "
                f"in the schema period before {recorded}, and would look for them in "
                f"the bucket and miss them. Fix: set bucketFrom back to {recorded}, or "
                "to another day after today. Deploy, and delete this pod."
            )
        if recorded_begun and bucket_from > recorded:
            rewritten = any(d >= day_number(recorded) for d in filesystem)
            if not rewritten:
                return refuse(
                    f"bucketFrom changed from {recorded} to {bucket_from}. The bucket holds "
                    f"the logs from {recorded} on, and Loki would look for the days before "
                    f"{bucket_from} in the schema period before the bucket's and miss "
                    f"them. Fix: set bucketFrom back to {recorded}. Deploy, and delete "
                    "this pod."
                )
            print(
                f"bucket-guard: the claim holds filesystem index from {recorded} on, so "
                "the bucket was removed and added again; logs the bucket holds for days "
                f"before {bucket_from} stay there and are not read."
            )

    if recorded != bucket_from:
        write_record(marker_file, str(bucket_from))
        print(f"bucket-guard: recorded bucketFrom {bucket_from}")
    if not os.path.exists(tenants_file):
        write_record(tenants_file, tenants_enabled)
        print(f"bucket-guard: recorded tenants.enabled {tenants_enabled}")
    print("bucket-guard: Loki may start")
    return 0


if __name__ == "__main__":
    sys.exit(main())
