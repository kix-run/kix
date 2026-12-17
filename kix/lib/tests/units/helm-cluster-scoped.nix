# Tests for the built-in cluster-scoped kinds a chart renders: helm.nix
# gives them no namespace, since the API server ignores one on them.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  publicKix,
  mkCluster,
  baseInstances,
  manifests,
  ...
}:

let
  helm = import ../../helm.nix {
    inherit lib;
    readRender = _: [
      {
        apiVersion = "admissionregistration.k8s.io/v1";
        kind = "ValidatingAdmissionPolicyBinding";
        metadata.name = "chart-binding";
        spec = {
          policyName = "chart-policy";
          validationActions = [ "Deny" ];
        };
      }
    ];
  };

  chartPackage = {
    meta.version = "test";
    build =
      { scope, ... }:
      let
        resources = helm.importChart {
          chart = "/nix/store/00000000000000000000000000000000-chart";
          inherit scope;
        };
      in
      resources.mkParts { root = resources.get "ValidatingAdmissionPolicyBinding" "chart-binding"; };
  };

  binding = lib.findFirst (m: (m.metadata.name or "") == "chart-binding") null (
    manifests (mkCluster [
      baseInstances
      { instances.infra.chart.package = chartPackage; }
    ])
  );
in
{
  helm-cluster-scoped-kind-has-no-namespace =
    (binding != null && !(binding.metadata ? namespace))
    || throw "chart ValidatingAdmissionPolicyBinding: ${builtins.toJSON (binding.metadata or null)}";

  # `wrapHelmResource` wrapped one object outside `importChart`. Reading it
  # now names its change record.
  helm-wrap-helm-resource-refused =
    let
      caught = import ../caught.nix { inherit lib; };
      refusal = (caught.loadCaughtFull ../../helm.nix { inherit lib; }).wrapHelmResource;
    in
    (!(builtins.tryEval publicKix.wrapHelmResource).success)
    && map (e: e.id or null) (caught.records refusal.thrown) == [ "K5369" ]
    || throw "wrapHelmResource: ${builtins.toJSON refusal}";
}
