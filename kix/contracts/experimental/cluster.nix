# Define the contract for a package that runs a Kubernetes cluster inside
# the host cluster and publishes how to reach it on `root.out`
# (`kix.contracts.experimental.cluster`). The `vcluster` package provides
# it, one instance per virtual cluster. No package reads it yet. The facts
# are for the flavor of a cluster definition that deploys into the inner
# cluster.
#
# The kubeconfig in `credentials` carries the cluster's CA, so the contract
# has no separate CA field. Kix's readiness of the provider's workloads
# covers whether the cluster accepts requests, so it has no readiness field
# either.
{
  lib,
  mkContract,
  credentialsField,
  ...
}:
let
  isString = builtins.isString;
  isPort = v: builtins.isInt v && v > 0 && v < 65536;
  isLabels = v: builtins.isAttrs v && lib.all isString (builtins.attrValues v);

  # What the inner definition's flavor reads. A provider sets every field,
  # so a flavor never guesses a default.
  factFields = {
    # The inner cluster's Kubernetes version, such as "1.36.6".
    kubernetesVersion = v: isString v && builtins.match "[0-9]+\\.[0-9]+.*" v != null;
    # The domain that Service names inside the inner cluster end in, such
    # as "cluster.local".
    clusterDomain = v: isString v && v != "";
    storageClassSync = builtins.isBool;
    networkPolicySync = builtins.isBool;
    podSecurity =
      v:
      builtins.elem v [
        "privileged"
        "baseline"
        "restricted"
      ];
    dns = v: builtins.isAttrs v && isLabels (v.podLabels or null) && isPort (v.port or null);
    apiServerPort = isPort;
  };

  fields = {
    # The address works only from inside the host cluster. The kubeconfig in
    # `credentials` points at it.
    inClusterEndpoint = {
      shape = "an https:// URL for the in-cluster API server";
      test = v: isString v && lib.hasPrefix "https://" v;
    };
    # The kubeconfig the provider writes for an administrator of the inner
    # cluster, with its CA.
    credentials = credentialsField { keys = [ "config" ]; };
    facts = {
      shape = "an attribute set { kubernetesVersion = \"<major>.<minor>...\"; clusterDomain = \"<domain>\"; storageClassSync = <bool>; networkPolicySync = <bool>; podSecurity = \"privileged\" | \"baseline\" | \"restricted\"; dns = { podLabels = <attrset of strings>; port = 1..65535; }; apiServerPort = 1..65535; }";
      test =
        v:
        builtins.isAttrs v
        && lib.all (f: v ? ${f} && factFields.${f} v.${f}) (builtins.attrNames factFields);
    };
  };
in
mkContract {
  name = "cluster";
  alias = "cluster";
  remedyNoun = "cluster provider";
  inherit fields;
}
