#!/usr/bin/env python3
"""Write the resources each built-in Kubernetes API group serves.

`scope.rbac` reads `kix/lib/core/rbac-resources.json` (through
`kix/lib/core/rbac-resources.nix`) to refuse a rule that names a resource no
built-in API group has, such as `deployment` instead of `deployments`. This
script is the only way to produce that file.

The data comes from the API discovery documents that Kubernetes keeps in its
repository (`api/discovery/api__v1.json` and `apis__<group>__<version>.json`),
read at the first release of every Kubernetes minor version that
`kix/lib/core/kubernetes.nix` supports, from `minimum` to
`window.maxVersion`. A resource is listed when any of those releases serves it
in any version of its group. `EXTRA` below adds the names that RBAC accepts
but discovery does not list.

    scripts/k8s-rbac-resources.py            # write the file
    scripts/k8s-rbac-resources.py --check    # fail if the file is stale

Run it again when a Kix release moves the supported Kubernetes versions.
"""

import argparse
import concurrent.futures
import json
import pathlib
import re
import sys
import urllib.error
import urllib.request

REPO = pathlib.Path(__file__).resolve().parent.parent
OUT = REPO / "kix" / "lib" / "core" / "rbac-resources.json"
KUBERNETES_NIX = REPO / "kix" / "lib" / "core" / "kubernetes.nix"
RAW = "https://raw.githubusercontent.com/kubernetes/kubernetes/v{version}/api/discovery/{name}"

# Names that RBAC rules use but API discovery does not list, by group. "*"
# as a subresource accepts any subresource of that resource.
EXTRA = {
    # Impersonation: the verb `impersonate` on users, groups, and
    # serviceaccounts in the core group, and on uids and userextras/<key> in
    # authentication.k8s.io.
    "": {
        # The EndpointRestrictions admission plugin checks `create` on
        # endpoints/restricted before it accepts an Endpoints object that
        # names a pod or a loopback address.
        "endpoints": ["restricted"],
        "users": [],
        "groups": [],
        # The kubelet authorizes its API as subresources of nodes
        # (pkg/kubelet/server/auth.go). Discovery lists only nodes/proxy.
        "nodes": [
            "checkpoint",
            "configz",
            "healthz",
            "log",
            "metrics",
            "pods",
            "proxy",
            "spec",
            "stats",
        ],
    },
    "authentication.k8s.io": {
        "uids": [],
        "userextras": ["*"],
    },
    "certificates.k8s.io": {
        # The CSR approver checks `create` on these subresources before it
        # approves a kubelet's client certificate request.
        "certificatesigningrequests": ["nodeclient", "selfnodeclient"],
        # Signer names for the verbs approve, sign, and attest.
        "signers": [],
    },
    # Kubernetes 1.25 removed PodSecurityPolicy, and roles written for older
    # clusters still grant `use` on it. The API server accepts such a rule.
    "policy": {"podsecuritypolicies": []},
}

# Subresources that apply to every resource. The OwnerReferencesPermissionEnforcement
# admission plugin checks `update` on <resource>/finalizers before it lets an
# object set blockOwnerDeletion on an owner of that resource.
ANY_RESOURCE_SUBRESOURCES = ["finalizers"]


def supported_minors():
    text = KUBERNETES_NIX.read_text()
    lo = re.search(r'minimum = "1\.(\d+)"', text)
    hi = re.search(r'maxVersion = "1\.(\d+)"', text)
    if not lo or not hi:
        sys.exit(f"cannot read minimum and window.maxVersion from {KUBERNETES_NIX}")
    return [f"1.{m}.0" for m in range(int(lo.group(1)), int(hi.group(1)) + 1)]


def fetch(version, name):
    url = RAW.format(version=version, name=name)
    with urllib.request.urlopen(url, timeout=60) as resp:
        return json.load(resp)


def discovery_files(version):
    groups = fetch(version, "apis.json")["groups"]
    names = [("", "api__v1.json")]
    for g in groups:
        for v in g["versions"]:
            names.append((g["name"], f"apis__{g['name']}__{v['version']}.json"))
    return names


def collect(versions):
    jobs = [(v, group, name) for v in versions for group, name in discovery_files(v)]
    resources = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
        lists = pool.map(lambda j: (j[1], fetch(j[0], j[2])), jobs)
        for group, doc in lists:
            for r in doc["resources"]:
                base, _, sub = r["name"].partition("/")
                subs = resources.setdefault(group, {}).setdefault(base, set())
                if sub:
                    subs.add(sub)
    for group, extra in EXTRA.items():
        for base, subs in extra.items():
            resources.setdefault(group, {}).setdefault(base, set()).update(subs)
    return {
        group: {base: sorted(subs) for base, subs in sorted(res.items())}
        for group, res in sorted(resources.items())
    }


def render(versions):
    doc = {
        "kubernetes": versions,
        "anyResourceSubresources": ANY_RESOURCE_SUBRESOURCES,
        "groups": collect(versions),
    }
    return json.dumps(doc, indent=2) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--check", action="store_true", help="fail if the file is stale"
    )
    args = parser.parse_args()
    versions = supported_minors()
    try:
        text = render(versions)
    except urllib.error.URLError as e:
        sys.exit(f"cannot fetch Kubernetes discovery documents: {e}")
    if args.check:
        if OUT.read_text() != text:
            sys.exit(
                f"{OUT.relative_to(REPO)} is stale. Run scripts/k8s-rbac-resources.py."
            )
        return
    OUT.write_text(text)
    print(f"wrote {OUT.relative_to(REPO)} from Kubernetes {', '.join(versions)}")


if __name__ == "__main__":
    main()
