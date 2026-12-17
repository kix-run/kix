# Tests that an optional instance that nothing activates is not checked
# against the cluster's substrate. It deploys nothing, so an availability
# override the substrate cannot reach must not stop the build
# (`substrateProblem` in `core/availability.nix`). Its `deps` keys are
# still checked, because a typo there is a mistake in the definition.

{
  mkCluster,
  evalFails,
  mkCmPackage,
  singleNode,
  ...
}:

let
  # A package whose `build` depends on its availability, so the first
  # package pass reads the availability to find the dependencies `build`
  # takes.
  # A package whose `build` depends on its availability and takes the
  # dependency `web`. Kix calls the package to find the dependencies `build`
  # takes, which reads its availability.
  levelBuildPackage =
    { availability, ... }:
    {
      meta.version = "test";
      build =
        if availability == "none" then
          {
            self,
            scope,
            web,
            ...
          }:
          {
            root = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "spare";
              extra.data.web = web.out.name;
            };
          }
        else
          {
            self,
            scope,
            web,
            ...
          }:
          {
            root = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "spare-${availability}";
              extra.data.web = web.out.name;
            };
          };
    };

  clusterWith = clusterWithDeps "web";

  # The cluster with the spare instance's dependency set under `depName`.
  clusterWithDeps = depName: optional: [
    singleNode
    (
      { ref, ... }:
      {
        instances.apps = {
          web.package = mkCmPackage { name = "web"; };
          spare = {
            package = levelBuildPackage;
            availability = "zone";
            deps.${depName} = ref.apps.web;
            inherit optional;
          };
        };
      }
    )
  ];
in
{
  # The inactive optional instance does not stop the build.
  inactive-optional-availability-not-checked =
    !(evalFails (mkCluster (clusterWith true)))
    || throw "an inactive optional instance with availability = \"zone\" on a single node stopped the build";

  # The same instance stops the build once it is active.
  inactive-optional-availability-active-fails = evalFails (mkCluster (clusterWith false));

  # A `deps` key the package does not take still fails on the inactive
  # optional instance.
  inactive-optional-availability-deps-typo-fails = evalFails (mkCluster (clusterWithDeps "wbe" true));
}
