"""Tests for layout.py against a stand-in for Garage's admin API.

Run: python3 -m unittest discover -s kix/packages/experimental/garage
"""

import importlib.util
import io
import os
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

os.environ.update(
    GARAGE_ADMIN_URL="http://garage-0.garage-headless.storage:3903",
    GARAGE_ADMIN_TOKEN="token",
    NODE_PREFIX="garage-",
    REPLICAS="3",
    REPLICATION_FACTOR="3",
    CAPACITY="1000",
    WAIT_SECONDS="5",
    POD_NAMESPACE="storage",
    POD_SELECTOR="app.kubernetes.io/name=garage",
    ZONE_LABEL="topology.kubernetes.io/zone",
)


def load():
    spec = importlib.util.spec_from_file_location(
        "layout", Path(__file__).with_name("layout.py")
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def role(node, zone):
    return {"id": node, "zone": zone, "capacity": 1000, "tags": []}


class Garage:
    """The admin API calls layout.py makes. `apply_takes` false stands for an
    apply that reached a pod without the staged changes."""

    def __init__(self, roles, up, apply_takes=True):
        self.version = 1
        self.roles = {r["id"]: r for r in roles}
        self.up = up
        self.staged = []
        self.apply_takes = apply_takes
        self.calls = []

    def __call__(self, method, path, body=None, query=None):
        self.calls.append(path)
        if path == "/v2/GetClusterStatus":
            return {"nodes": [{"id": n, "isUp": u} for n, u in self.up.items()]}
        if path == "/v2/GetClusterLayout":
            return {
                "version": self.version,
                "roles": list(self.roles.values()),
                "stagedRoleChanges": self.staged,
            }
        if path == "/v2/UpdateClusterLayout":
            self.staged = body["roles"]
            return {}
        if path == "/v2/ApplyClusterLayout":
            self.version = body["version"]
            if self.apply_takes:
                for c in self.staged:
                    if c.get("remove"):
                        self.roles.pop(c["id"], None)
                    else:
                        self.roles[c["id"]] = c
            self.staged = []
            return {"message": []}
        if path == "/v2/GetClusterLayoutHistory":
            return {"versions": [{"status": "Current"}]}
        raise AssertionError(f"unexpected call {method} {path}")


def run(garage, up, zones):
    layout = load()
    layout.call = garage
    layout.pod_zones = lambda: zones
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        try:
            layout.update_layout(up)
            return 0, err.getvalue()
        except SystemExit as e:
            return e.code, err.getvalue()


PODS = {"garage-0": "n0", "garage-1": "n1", "garage-2": "n2"}
ZONES = {"garage-0": "a", "garage-1": "b", "garage-2": "c"}


class LayoutTest(unittest.TestCase):
    def test_zone_comes_from_the_node(self):
        garage = Garage([], {n: True for n in PODS.values()})
        self.assertEqual(run(garage, PODS, ZONES)[0], 0)
        self.assertEqual(
            {r["id"]: r["zone"] for r in garage.roles.values()},
            {"n0": "a", "n1": "b", "n2": "c"},
        )

    def test_second_run_changes_nothing(self):
        garage = Garage(
            [role(n, ZONES[h]) for h, n in PODS.items()],
            {n: True for n in PODS.values()},
        )
        self.assertEqual(run(garage, PODS, ZONES)[0], 0)
        self.assertNotIn("/v2/ApplyClusterLayout", garage.calls)

    def test_removes_one_node(self):
        roles = [role(n, ZONES[h]) for h, n in PODS.items()] + [role("n3", "a")]
        garage = Garage(roles, {**{n: True for n in PODS.values()}, "n3": False})
        self.assertEqual(run(garage, PODS, ZONES)[0], 0)
        self.assertNotIn("n3", garage.roles)

    def test_refuses_two_removals_at_factor_3(self):
        roles = [role(n, ZONES[h]) for h, n in PODS.items()] + [
            role("n3", "a"),
            role("n4", "b"),
        ]
        garage = Garage(roles, {n: True for n in PODS.values()})
        code, err = run(garage, PODS, ZONES)
        self.assertEqual(code, 1)
        self.assertIn("write quorum", err)
        self.assertNotIn("/v2/UpdateClusterLayout", garage.calls)

    def test_apply_that_did_not_take_fails(self):
        garage = Garage([], {n: True for n in PODS.values()}, apply_takes=False)
        code, err = run(garage, PODS, ZONES)
        self.assertEqual(code, 1)
        self.assertIn("not in it", err)


if __name__ == "__main__":
    unittest.main()
