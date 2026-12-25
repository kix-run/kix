#!/usr/bin/env python3
"""
Check that a Valkey with Sentinel keeps one primary and its data while its pods
restart, on the kind cluster that runs clusters/test-valkey.nix.

Create and deploy the cluster first:

    scripts/kind-for-test.sh valkey

and run the deploy command it prints. Then run this script. The instance
`probe` (clusters/valkey-probe.nix) appends numbers to a list without a pause.
The script restarts the pods with `kubectl rollout restart`, and after each
restart checks that:

  - exactly one pod is the primary, and every Sentinel names it
  - every other pod is in sync with it
  - every number that Valkey confirmed is in the list

With --failures it then deletes every pod at once, kills the primary's pod with
no time to hand over, kills only the primary's process, starts all pods together
after one of them missed a failover, and freezes the primary's process for 20
seconds. After each it makes the first two checks and that the probe can write
again. Valkey copies a write to the replicas after it has confirmed it, so a primary that is
lost can lose the last ones; the script prints how many. A primary that returns
takes writes on the connections it still has until Sentinel makes it a replica,
which can be 10 seconds. For the frozen primary the script therefore also counts
the writes of a client that kept its connection.

Usage: scripts/kind-valkey.py [--restarts N] [--failures] [--kubeconfig FILE]
           [--namespace NS] [--instance NAME] [--probe NS/NAME]
"""

import argparse
import subprocess
import sys
import time

failed = False


def check(what, ok, detail=""):
    global failed
    failed = failed or not ok
    print(
        ("ok    " if ok else "FAIL  ") + what + (f"  ({detail})" if detail else ""),
        flush=True,
    )


def kubectl(*args, may_fail=False):
    r = subprocess.run(
        ["kubectl", "--kubeconfig", opts.kubeconfig, *args],
        capture_output=True,
        text=True,
    )
    if r.returncode and not may_fail:
        sys.exit(f"kubectl {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout.strip()


def in_pod(pod, script):
    """Run a shell script in a pod's valkey container, which has the password."""
    return kubectl(
        "exec", "-n", opts.namespace, pod, "-c", "valkey", "--", "sh", "-c", script,
        may_fail=True,
    )  # fmt: skip


def pods():
    replicas = kubectl(
        "get", "-n", opts.namespace, f"statefulset/{opts.instance}",
        "-o", "jsonpath={.spec.replicas}",
    )  # fmt: skip
    return [f"{opts.instance}-{i}" for i in range(int(replicas))]


def problems():
    """Return what is wrong with the primary and the replicas, as a list."""
    names = pods()
    primaries, wrong = [], []
    for pod in names:
        info = in_pod(pod, "valkey-cli INFO replication | tr -d '\\r'")
        fields = dict(line.split(":", 1) for line in info.splitlines() if ":" in line)
        if fields.get("role") == "master":
            primaries.append(pod)
            if fields.get("connected_slaves") != str(len(names) - 1):
                wrong.append(f"{pod} has {fields.get('connected_slaves')} replicas")
        elif fields.get("master_link_status") != "up":
            wrong.append(f"{pod} is not in sync")
    if len(primaries) != 1:
        wrong.append(f"primaries: {', '.join(primaries) or 'none'}")
    for pod in names:
        named = in_pod(
            pod,
            "env -u REDISCLI_AUTH valkey-cli -p 26379 "
            "SENTINEL GET-PRIMARY-ADDR-BY-NAME primary | head -n 1",
        ).split(".")[0]
        if [named] != primaries:
            wrong.append(f"the Sentinel of {pod} names {named or 'nobody'}")
    return wrong


def settle(seconds):
    """Wait up to `seconds` until nothing is wrong, and return what still is."""
    end = time.time() + seconds
    while (wrong := problems()) and time.time() < end:
        time.sleep(3)
    return wrong


def in_probe(*command):
    namespace, name = opts.probe.split("/")
    return kubectl("exec", "-n", namespace, f"deploy/{name}", "--", *command)


def confirmed():
    return in_probe("cat", "/tmp/confirmed").split()


def lost():
    """Return the confirmed numbers that are missing from the list."""
    # Read what was confirmed first: the list then holds at least those.
    numbers = confirmed()
    for pod in pods():
        if in_pod(pod, "valkey-cli ROLE | head -n 1") == "master":
            stored = set(in_pod(pod, "valkey-cli LRANGE log 0 -1").split())
            return [n for n in numbers if n not in stored]
    return numbers


def rollout():
    kubectl(
        "rollout", "status", "-n", opts.namespace, f"statefulset/{opts.instance}",
        "--timeout=600s",
    )  # fmt: skip


def restarts(count):
    for n in range(1, count + 1):
        start = time.time()
        kubectl(
            "rollout", "restart", "-n", opts.namespace, f"statefulset/{opts.instance}"
        )
        rollout()
        took = f"{time.time() - start:.0f}s"
        wrong = settle(15)
        check(
            f"restart {n}: one primary, all in sync",
            not wrong,
            "; ".join(wrong) or took,
        )
        missing = lost()
        check(
            f"restart {n}: no confirmed write lost",
            not missing,
            f"{len(missing)} of {len(confirmed())}",
        )
        if missing:
            return


def failures():
    def recovered(what, before):
        rollout()
        wrong = settle(60)
        check(f"{what}: one primary, all in sync", not wrong, "; ".join(wrong))
        writes = len(confirmed())
        time.sleep(5)
        check(f"{what}: the probe writes again", len(confirmed()) > writes)
        print(f"      {len(lost()) - before} confirmed writes lost", flush=True)

    before = len(lost())
    kubectl("delete", "pod", "-n", opts.namespace, *pods())
    recovered("all pods deleted", before)

    before = len(lost())
    kubectl(
        "delete", "pod", "-n", opts.namespace, primary_pod(), "--force",
        "--grace-period=0",
    )  # fmt: skip
    recovered("primary killed", before)

    before = len(lost())
    crash_primary()
    recovered("primary's process crashed", before)

    before = len(lost())
    return_after_failover()
    recovered("all pods stopped, one with old data", before)
    check("the data of the last primary is kept", len(lost()) <= before)

    before = len(lost())
    open_connection_lost = freeze_primary()
    recovered("primary frozen", before)
    print(
        f"      {open_connection_lost()} confirmed writes lost by a client that kept"
        " its connection",
        flush=True,
    )


def primary_pod():
    (primary,) = [
        p for p in pods() if in_pod(p, "valkey-cli ROLE | head -n 1") == "master"
    ]
    return primary


def containerd_task():
    """The ctr command for tasks on the node of the primary's pod, and the ID of
    its valkey container."""
    node, container = kubectl(
        "get", "pod", "-n", opts.namespace, primary_pod(), "-o",
        "jsonpath={.spec.nodeName} "
        '{.status.containerStatuses[?(@.name=="valkey")].containerID}',
    ).split()  # fmt: skip
    task = ["docker", "exec", node, "ctr", "-n", "k8s.io", "task"]
    return task, container.removeprefix("containerd://")


def crash_primary():
    """Kill the primary's process. The kubelet starts the container again."""
    task, container = containerd_task()
    subprocess.run([*task, "kill", "--signal", "SIGKILL", container], check=True)
    time.sleep(10)


def return_after_failover():
    """Keep the primary's pod away while another takes over and gets writes, then
    stop all pods and start them together."""
    away = primary_pod()
    nodes = kubectl("get", "nodes", "-o", "name").split()
    force = ("-n", opts.namespace, "--force", "--grace-period=0")
    kubectl("cordon", *nodes)
    try:
        kubectl("delete", "pod", *force, away)
        time.sleep(30)
        kubectl("delete", "pod", *force, *(p for p in pods() if p != away))
    finally:
        kubectl("uncordon", *nodes)


def freeze_primary():
    """Stop the primary's process for 20 seconds while a client is connected to it.

    Return a function that counts the writes the client saw confirmed and that
    are not in the list."""
    primary = primary_pod()
    task, container = containerd_task()

    in_pod(primary, "valkey-cli DEL log-open")
    namespace, name = opts.probe.split("/")
    host = f"{primary}.{opts.instance}-headless.{opts.namespace}.svc"
    client = subprocess.Popen(
        ["kubectl", "--kubeconfig", opts.kubeconfig, "exec", "-n", namespace,
         f"deploy/{name}", "--", "valkey-cli", "-h", host, "-r", "4000", "-i", "0.01",
         "RPUSH", "log-open", "x"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )  # fmt: skip
    time.sleep(2)
    subprocess.run([*task, "pause", container], check=True)
    try:
        time.sleep(20)
    finally:
        subprocess.run([*task, "resume", container], check=True)

    def count():
        replies = client.communicate()[0].splitlines()
        stored = int(in_pod(primary_pod(), "valkey-cli LLEN log-open"))
        return sum(r.isdigit() for r in replies) - stored

    return count


parser = argparse.ArgumentParser(description=__doc__.strip().split("\n\n")[0])
parser.add_argument("--restarts", type=int, default=20)
parser.add_argument("--failures", action="store_true")
parser.add_argument("--kubeconfig", default="/tmp/kc-kix-valkey")
parser.add_argument("--namespace", default="cache")
parser.add_argument("--instance", default="sentinel")
parser.add_argument("--probe", default="cache/probe")
opts = parser.parse_args()

check("before: one primary, all in sync", not (wrong := settle(60)), "; ".join(wrong))
check("before: no confirmed write lost", not lost())
restarts(opts.restarts)
if opts.failures:
    failures()
sys.exit(failed)
