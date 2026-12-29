#!/usr/bin/env python3
"""Vendor the kube-prometheus-stack chart's rules into prometheus-default-rules.

`rules/chart.json` in the package names the chart version. This script renders
that version with every rule group on, and writes each PrometheusRule's
spec to `rules/<group>-prometheusrule.json`. The package replaces the release
name `prometheus` and the namespace `monitoring-system` when it builds.

    uv run scripts/vendor-default-rules.py                  # write the files
    uv run scripts/vendor-default-rules.py --version 84.5.0 # move to a version
    uv run scripts/vendor-default-rules.py --check          # fail if they differ

`--check` runs in CI on every pull request that touches a package. Needs Helm,
from PATH or through Nix.
"""

import argparse
import json
import pathlib
import shutil
import subprocess
import sys

import yaml

REPO = pathlib.Path(__file__).resolve().parent.parent
PKG = REPO / "kix" / "packages" / "experimental" / "prometheus-default-rules"
RULES = PKG / "rules"
SOURCE = RULES / "chart.json"
PREFIX = "prometheus-kube-prometheus-"
SUFFIX = "-prometheusrule.json"
# The package has an option for each of these too, off by default.
OFF_IN_THE_CHART = [
    "k8sContainerCpuLimits",
    "k8sContainerCpuRequests",
    "k8sContainerMemoryLimits",
    "k8sContainerMemoryRequests",
]


def render_chart(source: dict) -> str:
    helm = ["helm"]
    if not shutil.which("helm"):
        helm = [str(REPO / "scripts" / "locked-tool"), "kubernetes-helm", "helm"]
    command = [
        *helm,
        "template",
        "prometheus",
        source["chart"],
        "--version",
        source["version"],
        "--namespace",
        "monitoring-system",
        *(f"--set=defaultRules.rules.{group}=true" for group in OFF_IN_THE_CHART),
    ]
    result = subprocess.run(command, cwd=REPO, stdout=subprocess.PIPE, text=True)
    if result.returncode:
        sys.exit(f"Helm could not render {source['chart']} {source['version']}.")
    return result.stdout


def rule_files(manifests: str) -> dict[str, str]:
    """Return `file name -> content` for every PrometheusRule."""
    files = {}
    for doc in yaml.safe_load_all(manifests):
        if doc and doc["kind"] == "PrometheusRule":
            group = doc["metadata"]["name"].removeprefix(PREFIX)
            spec = json.dumps(doc["spec"], indent=2, sort_keys=True)
            files[f"{group}{SUFFIX}"] = spec + "\n"
    return files


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="write nothing")
    parser.add_argument("--version", help="the chart version to move to")
    args = parser.parse_args()
    if args.check and args.version:
        parser.error("--check compares with the version in rules/chart.json")

    source = json.loads(SOURCE.read_text())
    if args.version:
        source["version"] = args.version
    chart = f"kube-prometheus-stack {source['version']}"

    wanted = rule_files(render_chart(source))
    if not wanted:
        sys.exit(f"{chart} renders no PrometheusRule.")
    package = (PKG / "default.nix").read_text()
    unknown = [n for n in wanted if f'"{n.removesuffix(SUFFIX)}"' not in package]
    if unknown:
        sys.exit(
            f"{chart} has rules that `ruleFiles` in {PKG.relative_to(REPO)}/default.nix "
            f"does not list, so no cluster would get them: {', '.join(unknown)}"
        )

    present = {p.name: p for p in RULES.glob(f"*{SUFFIX}")}
    differ = sorted(
        n
        for n, text in wanted.items()
        if n not in present or present[n].read_text() != text
    )
    gone = sorted(set(present) - set(wanted))
    if args.check:
        if differ or gone:
            sys.exit(
                f"These files in {RULES.relative_to(REPO)} are not the rules of {chart}: "
                f"{', '.join(differ + gone)}. "
                "Run `uv run scripts/vendor-default-rules.py` and commit the result."
            )
        print(f"{len(wanted)} files match {chart}")
        return

    SOURCE.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")
    for name in differ:
        (RULES / name).write_text(wanted[name])
    for name in gone:
        present[name].unlink()
    print(f"{chart}: wrote {len(differ)} files, deleted {len(gone)}")


if __name__ == "__main__":
    main()
