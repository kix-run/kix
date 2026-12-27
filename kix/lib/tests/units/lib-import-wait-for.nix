# Tests for `kix.mkImport { waitFor; }`: the marker tells the deploy that it is
# enough that the object exists.
# Loaded by ../default.nix with the other files in this directory.

{
  eval,
  mkCluster,
  evalFails,
  ...
}:

let
  keys = (import ../../core/annotations.nix).keys;

  clusterWith =
    importArgs: mkCluster [ { instances.queue.broker.package = eval.mkImport importArgs; } ];

  service = {
    kind = "Service";
    apiVersion = "v1";
    out.name = "broker";
  };

  waitForOf =
    args:
    (clusterWith args)
    .instances.queue.broker.root.rawManifest.metadata.annotations.${keys.importWaitFor} or null;
in
{
  lib-import-wait-for-existence-is-on-the-marker =
    waitForOf (service // { waitFor = "existence"; }) == "existence"
    || throw "the marker carries ${
      builtins.toJSON (waitForOf (service // { waitFor = "existence"; }))
    }";

  lib-import-waits-for-readiness-by-default =
    waitForOf service == null || throw "the marker carries ${builtins.toJSON (waitForOf service)}";

  lib-import-wait-for-takes-one-value =
    (
      evalFails (clusterWith (service // { waitFor = "readiness"; }))
      && !(evalFails (clusterWith (service // { waitFor = "existence"; })))
    )
    || throw "waitFor = \"readiness\" was accepted";

  # Without a kind and a name the deploy looks for nothing.
  lib-import-wait-for-needs-a-named-object =
    (
      evalFails (clusterWith {
        out.fqdn = "broker.example.com";
        waitFor = "existence";
      })
      && !(evalFails (clusterWith {
        out.fqdn = "broker.example.com";
      }))
    )
    || throw "waitFor was accepted on an import that names no object";
}
