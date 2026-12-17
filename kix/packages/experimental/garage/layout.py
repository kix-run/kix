"""Assign a Garage cluster layout role to every pod of the StatefulSet.

Garage serves no data until an administrator gives each node a role in the
cluster layout. This script does that through the admin API, so a deploy
leaves the cluster with one storage role per pod:

1. Wait until a node with each expected hostname (the pod names
   `<prefix>0` to `<prefix><replicas - 1>`) is up.
2. Give each of those nodes the role `zone = <zone of its pod's Kubernetes
   node>` (the ZONE_LABEL label, or the node's name without one),
   `capacity = CAPACITY`, no tags, where its role differs. Garage puts the
   copies of each partition in as many zones as it can, so the copies sit
   in different failure domains while there are enough of them.
3. Remove the role of every node in the layout that is none of those nodes:
   a pod scaled away, or a pod whose metadata volume was replaced and that
   came back with a new node ID. It refuses to remove more nodes than the
   replication factor less its write quorum, one at factor 3, since more
   can leave a partition without a write quorum.
4. Apply the staged changes as the next layout version, read the layout
   back, and fail unless it holds every role asked for. When it removed
   nodes, wait until Garage sees them down and acknowledge the new version
   for them, since a deleted pod never does (see `retire`).

Every call goes to one pod (GARAGE_ADMIN_URL names pod 0): staged changes
live on the pod that received them until gossip spreads them, so an apply
sent to another pod could commit nothing.
5. Wait until the admin API's /health reports that every partition has a
   quorum.

Each step reads the current state first, so a second run changes nothing.
"""

import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

URL = os.environ["GARAGE_ADMIN_URL"].rstrip("/")
TOKEN = os.environ["GARAGE_ADMIN_TOKEN"]
PREFIX = os.environ["NODE_PREFIX"]
REPLICAS = int(os.environ["REPLICAS"])
REPLICATION_FACTOR = int(os.environ["REPLICATION_FACTOR"])
CAPACITY = int(os.environ["CAPACITY"])
# Garage's write quorum at this factor is RF + 1 - ceil(RF / 2)
# (src/rpc/replication_mode.rs); removing more nodes than RF less that at
# once can leave a partition with too few copies to write.
MAX_REMOVALS = REPLICATION_FACTOR - (
    REPLICATION_FACTOR + 1 - (REPLICATION_FACTOR + 1) // 2
)
DEADLINE = time.monotonic() + int(os.environ["WAIT_SECONDS"])
NAMESPACE = os.environ["POD_NAMESPACE"]
SELECTOR = os.environ["POD_SELECTOR"]
ZONE_LABEL = os.environ["ZONE_LABEL"]
SA = "/var/run/secrets/kubernetes.io/serviceaccount"


def call(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        URL + path,
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read()
    return json.loads(raw) if raw else None


def fail(message):
    print(f"garage layout: {message}", file=sys.stderr)
    sys.exit(1)


def wait_for_nodes():
    expected = {f"{PREFIX}{i}" for i in range(REPLICAS)}
    while True:
        try:
            status = call("GET", "/v2/GetClusterStatus")
            up = {
                n["hostname"]: n["id"]
                for n in status["nodes"]
                if n.get("isUp") and n.get("hostname") in expected
            }
            missing = sorted(expected - set(up))
            if not missing:
                return up
            reason = f"nodes not up yet: {', '.join(missing)}"
        except urllib.error.HTTPError:
            # The API answered, so waiting will not change the answer.
            raise
        except (urllib.error.URLError, OSError) as e:
            reason = f"admin API not reachable: {e}"
        if time.monotonic() > DEADLINE:
            fail(f"gave up waiting, {reason}")
        print(f"waiting: {reason}", flush=True)
        time.sleep(5)


def kube(path):
    with open(f"{SA}/token") as f:
        token = f.read()
    req = urllib.request.Request(
        "https://kubernetes.default.svc" + path,
        headers={"Authorization": f"Bearer {token}"},
    )
    ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")
    with urllib.request.urlopen(req, timeout=30, context=ctx) as resp:
        return json.loads(resp.read())


def pod_zones():
    """Return the Garage zone of each pod, by pod name: its node's zone
    label, or the node's name when the node has none."""
    pods = kube(
        f"/api/v1/namespaces/{NAMESPACE}/pods?"
        + urllib.parse.urlencode({"labelSelector": SELECTOR})
    )["items"]
    zones = {}
    for p in pods:
        node = p["spec"].get("nodeName")
        if node:
            labels = kube(f"/api/v1/nodes/{node}")["metadata"].get("labels", {})
            zones[p["metadata"]["name"]] = labels.get(ZONE_LABEL) or node
    return zones


def update_layout(up):
    nodes = pod_zones()
    unplaced = sorted(h for h in up if not nodes.get(h))
    if unplaced:
        fail(f"no Kubernetes node found for {', '.join(unplaced)}")

    layout = call("GET", "/v2/GetClusterLayout")
    if layout["stagedRoleChanges"]:
        print("reverting role changes staged outside this job", flush=True)
        call("POST", "/v2/RevertClusterLayout")
        layout = call("GET", "/v2/GetClusterLayout")

    current = {r["id"]: r for r in layout["roles"]}
    changes = []
    for host, node in sorted(up.items()):
        role = current.get(node)
        want = {"zone": nodes[host], "capacity": CAPACITY, "tags": []}
        if role is None or any(role.get(k) != v for k, v in want.items()):
            changes.append({"id": node, **want})

    stale = sorted(set(current) - set(up.values()))
    if len(stale) > MAX_REMOVALS:
        fail(
            f"the layout holds {len(stale)} nodes that are no longer pods of this "
            f"StatefulSet ({', '.join(stale)}). Removing more than {MAX_REMOVALS} at "
            "once can leave a partition without a write quorum. Restore the "
            "missing pods and scale down by one pod per deploy, or remove the "
            "nodes one at a time with `garage layout remove`."
        )
    changes += [{"id": node, "remove": True} for node in stale]

    if not changes:
        print(f"layout version {layout['version']} already matches", flush=True)
        return
    for c in changes:
        print(f"staging {json.dumps(c)}", flush=True)
    call("POST", "/v2/UpdateClusterLayout", {"roles": changes})
    version = layout["version"] + 1
    applied = call("POST", "/v2/ApplyClusterLayout", {"version": version})
    for line in applied.get("message", []):
        print(line, flush=True)
    check_applied(version, changes)
    if stale:
        retire(stale, version)


def check_applied(version, changes):
    """Fail unless the current layout is `version` and holds `changes`."""
    layout = call("GET", "/v2/GetClusterLayout")
    roles = {r["id"]: r for r in layout["roles"]}

    def held(c):
        if c.get("remove"):
            return c["id"] not in roles
        role = roles.get(c["id"])
        return role is not None and all(
            role.get(k) == c[k] for k in ("zone", "capacity", "tags")
        )

    missing = [c["id"] for c in changes if not held(c)]
    if layout["version"] != version or missing:
        fail(
            f"after applying layout version {version}, Garage holds version "
            f"{layout['version']}, and these role changes are not in it: {', '.join(missing) or 'none'}"
        )


def retire(removed, version):
    """Let the new layout version take over from nodes that are gone.

    Garage keeps the old version live until every node of it acknowledges
    the new one, and a deleted pod never does. Once Garage sees the removed
    nodes down, mark their acknowledgement done. Without allowMissingData
    this moves only the dead nodes' trackers: the live nodes still copy
    every partition before the old version retires.
    """
    while True:
        status = call("GET", "/v2/GetClusterStatus")
        still_up = sorted(
            n["id"] for n in status["nodes"] if n["id"] in removed and n.get("isUp")
        )
        if not still_up:
            break
        if time.monotonic() > DEADLINE:
            fail(f"removed nodes are still up: {', '.join(still_up)}")
        print(
            f"waiting for removed nodes to go down: {', '.join(still_up)}", flush=True
        )
        time.sleep(5)
    history = call("GET", "/v2/GetClusterLayoutHistory")
    if sum(v["status"] != "Historical" for v in history["versions"]) < 2:
        return
    skipped = call(
        "POST",
        "/v2/ClusterLayoutSkipDeadNodes",
        {"version": version, "allowMissingData": False},
    )
    print(
        f"acknowledged version {version} for removed nodes {skipped['ackUpdated']}",
        flush=True,
    )


def wait_for_quorum():
    while True:
        try:
            # urlopen raises HTTPError for the 503 Garage answers without a
            # quorum, so reaching the next line means 200.
            with urllib.request.urlopen(URL + "/health", timeout=10):
                print("every partition has a quorum", flush=True)
                return
        except urllib.error.HTTPError as e:
            reason = f"/health answered {e.code}"
        except (urllib.error.URLError, OSError) as e:
            reason = f"admin API not reachable: {e}"
        if time.monotonic() > DEADLINE:
            fail(f"gave up waiting for a quorum, {reason}")
        print(f"waiting: {reason}", flush=True)
        time.sleep(5)


def main():
    try:
        update_layout(wait_for_nodes())
    except urllib.error.HTTPError as e:
        fail(f"{e.url} answered {e.code}: {e.read().decode(errors='replace')}")
    wait_for_quorum()


if __name__ == "__main__":
    main()
