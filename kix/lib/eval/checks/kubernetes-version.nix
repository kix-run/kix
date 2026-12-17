# Check the cluster's `k8sVersion` against the Kubernetes versions this Kix
# release supports. A package refuses the cluster only where its own range
# says so.
{ lib }:

let
  versions = import ../../core/version.nix { inherit lib; };
  kubernetes = import ../../core/kubernetes.nix;
in
{
  clusterName,
  # `k8sVersion`, or null when the cluster sets none.
  k8sVersion,
}:
{
  # Refuse a version older than the oldest Kubernetes Kix runs against, so
  # the build fails before a deploy would.
  assertions =
    lib.optional (k8sVersion != null && versions.atLeast k8sVersion kubernetes.minimum == false)
      {
        assertion = false;
        id = "K7858";
        message = "cluster '${clusterName}' sets k8sVersion to ${k8sVersion}, but Kix requires Kubernetes ${kubernetes.minimum} or newer.";
        fix = "Upgrade the cluster to Kubernetes ${kubernetes.minimum} or newer and update k8sVersion, or use Kix 0.11 or older with this cluster.";
      };

  # Report a version outside the versions this release supports.
  warnings =
    let
      inherit (kubernetes) window;
      inside =
        versions.atLeast k8sVersion window.minVersion != false
        && versions.atMost k8sVersion window.maxVersion != false;
    in
    lib.optional (k8sVersion != null && !inside) {
      rule = "library.k8sVersionOutsideWindow";
      message = "cluster '${clusterName}' sets k8sVersion to ${k8sVersion}. This version of Kix supports Kubernetes ${window.minVersion} to ${window.maxVersion} and has not been tested on Kubernetes ${k8sVersion}. The build continues and still checks each package's Kubernetes version range, and deploys may still work.";
      fix = "Review the `kix plan` output before deploying. To clear this warning, move the cluster to Kubernetes ${window.minVersion} to ${window.maxVersion} and update k8sVersion.";
    };
}
