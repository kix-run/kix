# Tests for the Kubernetes range that metrics-server declares in meta.k8s.
# The meta check runs directly, because a failed meta assertion fails the
# cluster before its messages can be read.

{ lib, kixlib, ... }:

let
  packagePath = ../../../packages/experimental/metrics-server;
  metaLib = import ../../meta.nix { inherit lib; };

  meta =
    (import packagePath {
      inherit lib;
      kix = kixlib;
      scope = {
        instanceName = "metrics-server";
        namespaceName = "metrics-server";
      };
      availability = "none";
    }).meta;

  check =
    k8sVersion:
    metaLib.checkMetaStatic {
      packageMeta = meta;
      instanceName = "metrics-server";
      namespaceName = "metrics-server";
      clusterConfig = { inherit k8sVersion; };
      resolvedDepMeta = { };
      resolutionIndex.byKey = { };
    };
  refusals = v: map (a: a.message) (builtins.filter (a: !a.assertion) (check v).assertions);
  warnings = v: map (w: w.message) (check v).warnings;
  found =
    lib.genAttrs
      [
        "1.30"
        "1.33"
        "1.34"
        "1.37"
      ]
      (v: {
        refusals = refusals v;
        warnings = warnings v;
      });
in
{
  # The compatibility matrix says 1.34 and later, with no upper bound, and
  # no older version is known to fail. So 1.30 and 1.33 build with a warning
  # that names the matrix, and 1.34, 1.37, and a cluster with no version
  # build without one.
  metrics-server-k8s-range =
    (
      builtins.all (v: v.refusals == [ ]) (builtins.attrValues found)
      && builtins.length found."1.30".warnings == 1
      && builtins.length found."1.33".warnings == 1
      && lib.hasInfix "Compatibility Matrix" (builtins.head found."1.33".warnings)
      && found."1.34".warnings == [ ]
      && found."1.37".warnings == [ ]
      && refusals null == [ ]
      && warnings null == [ ]
    )
    || throw "metrics-server-k8s-range: ${builtins.toJSON found}";
}
