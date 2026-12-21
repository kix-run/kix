# Tests that the package index says when a definition leaves
# `cluster.capabilities.multiNode` unset, so `kix deploy` can refuse it on a
# cluster with one node ([K0073]).

{ mkCluster, ... }:

let
  indexOf = modules: (mkCluster modules).packageIndexContent;
  withMultiNode = value: [ { cluster.capabilities.multiNode = value; } ];
in
{
  package-index-multi-node-unset =
    (
      (indexOf [ ]).multiNodeUnset or false
      && !((indexOf (withMultiNode false)) ? multiNodeUnset)
      && !((indexOf (withMultiNode true)) ? multiNodeUnset)
    )
    || throw "multiNodeUnset: ${builtins.toJSON (indexOf [ ])}";
}
