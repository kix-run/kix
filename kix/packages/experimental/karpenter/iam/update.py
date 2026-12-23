"""The IAM policies the Karpenter controller needs, for scripts/vendor-crds.py.

Upstream publishes them only inside a CloudFormation template, as one JSON
document per managed policy, so a list of URLs does not fit. Placeholders
such as `${AWS::Region}` stay in the text, and default.nix replaces them.
"""

import json

import yaml
from vendor_crds import VendorError, fetch

# `release` in default.nix, and the tag in crds/sources.txt.
URL = (
    "https://raw.githubusercontent.com/aws/karpenter-provider-aws/v1.15.5/"
    "website/content/en/preview/getting-started/"
    "getting-started-with-karpenter/cloudformation.yaml"
)

# CloudFormation resource -> file name.
POLICIES = {
    "NodeLifecyclePolicy": "node-lifecycle.json",
    "IAMIntegrationPolicy": "iam-integration.json",
    "EKSIntegrationPolicy": "eks-integration.json",
    "InterruptionPolicy": "interruption.json",
    "ZonalShiftPolicy": "zonal-shift.json",
    "ResourceDiscoveryPolicy": "resource-discovery.json",
}


class _Loader(yaml.SafeLoader):
    """SafeLoader that reads CloudFormation's short tags (`!Sub`) as their
    plain value."""


def _plain(loader, _suffix, node):
    if isinstance(node, yaml.ScalarNode):
        return loader.construct_scalar(node)
    if isinstance(node, yaml.SequenceNode):
        return loader.construct_sequence(node, deep=True)
    return loader.construct_mapping(node, deep=True)


_Loader.add_multi_constructor("!", _plain)


def policies() -> dict[str, dict]:
    resources = yaml.load(fetch(URL), Loader=_Loader)["Resources"]
    found = {
        name
        for name, resource in resources.items()
        if resource["Type"] == "AWS::IAM::ManagedPolicy"
    }
    if found != POLICIES.keys():
        raise VendorError(
            f"{URL}: managed policies are {', '.join(sorted(found))}. "
            "Update POLICIES and the policies default.nix joins."
        )
    return {
        file: json.loads(resources[name]["Properties"]["PolicyDocument"])
        for name, file in POLICIES.items()
    }
