# Copy node labels from Kubernetes to Mayastor.
#
# Mayastor's `nodeSpreadTopologyKey` reads the labels Mayastor keeps on its
# own node records in etcd, which io-engine registers with no labels. This
# script reads each label key in LABEL_KEYS from the Kubernetes Node of each
# node in NODES and sets it on the Mayastor node of the same name through
# api-rest at REST_URL, replacing any value set before. It exits non-zero
# when a Node lacks a key or a call fails, so the Job retries and the deploy
# reports it.
import json
import os
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

ACCOUNT = "/var/run/secrets/kubernetes.io/serviceaccount"


def kubernetes_labels(node):
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    if ":" in host:
        host = f"[{host}]"
    port = os.environ["KUBERNETES_SERVICE_PORT"]
    with open(f"{ACCOUNT}/token") as f:
        token = f.read().strip()
    request = urllib.request.Request(
        f"https://{host}:{port}/api/v1/nodes/{urllib.parse.quote(node)}",
        headers={"Authorization": f"Bearer {token}"},
    )
    context = ssl.create_default_context(cafile=f"{ACCOUNT}/ca.crt")
    with urllib.request.urlopen(request, context=context, timeout=30) as response:
        return json.load(response)["metadata"].get("labels", {})


def set_mayastor_label(rest, node, key, value):
    # api-rest takes the key and value as one path segment that may hold a
    # slash (`x-actix-tail-match` on put_node_label in
    # control-plane/rest/openapi-specs/v0_api_spec.yaml upstream).
    label = urllib.parse.quote(f"{key}={value}", safe="/=")
    request = urllib.request.Request(
        f"{rest}/v0/nodes/{urllib.parse.quote(node)}/label/{label}?overwrite=true",
        method="PUT",
    )
    with urllib.request.urlopen(request, timeout=30):
        pass


def main():
    rest = os.environ["REST_URL"].rstrip("/")
    nodes = os.environ["NODES"].split()
    keys = os.environ["LABEL_KEYS"].split()
    problems = []
    for node in nodes:
        labels = kubernetes_labels(node)
        for key in keys:
            value = labels.get(key)
            if value is None:
                problems.append(f"Kubernetes node {node} has no label {key}")
                continue
            try:
                set_mayastor_label(rest, node, key, value)
            except urllib.error.HTTPError as e:
                body = e.read().decode(errors="replace")
                problems.append(
                    f"PUT label {key}={value} on Mayastor node {node}: HTTP {e.code} {body}"
                )
                continue
            print(f"{node}: {key}={value}")
    if problems:
        for p in problems:
            print(p, file=sys.stderr)
        sys.exit(1)


main()
