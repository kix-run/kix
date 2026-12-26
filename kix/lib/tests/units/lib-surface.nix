# Tests for `surface.nix`, which lists every name in the three sets called
# `kix`.
# Loaded by ../default.nix with the other files in this directory.

{
  lib,
  kixlib,
  publicKix,
  ...
}:

let
  surface = import ../../surface.nix { inherit lib; };
  moduleOwn = {
    mkImport = "mkImport";
    interface = "interface";
  };
  # Return the names of `set` whose value throws when forced.
  # `surface.select` only finds a listed but undefined name when something
  # reads it, so this test reads them all.
  throwingNames =
    set:
    builtins.filter (n: !(builtins.tryEval (builtins.seq set.${n} true)).success) (
      builtins.attrNames set
    );
in
{
  lib-surface-package-set-evaluates =
    throwingNames (import ../../vocab/default.nix { inherit lib; }) == [ ]
    || throw "every name in the package kix set should evaluate";

  lib-surface-cluster-set-evaluates =
    throwingNames publicKix == [ ] || throw "every name in the cluster kix set should evaluate";

  lib-surface-refuses-unknown-audience =
    !(builtins.tryEval (
      surface.select {
        audience = "cluster";
        values = { };
      }
    )).success;

  # Cluster definitions keep their own `mkEnv`, and share `version` and
  # `image` with packages.
  lib-surface-cluster-set =
    builtins.isFunction publicKix.mkEnv
    && publicKix.version == kixlib.version
    && publicKix ? image
    && publicKix.untrackedRef "outside" == kixlib.untrackedRef "outside"
    && !(kixlib ? mkEnv)
    && !(kixlib ? mkImport)
    && !(publicKix ? mergeEnv);

  lib-surface-module-set =
    builtins.attrNames (
      surface.select {
        audience = "modules";
        values = kixlib // moduleOwn;
        own = moduleOwn;
      }
    ) == [
      "interface"
      "mkImport"
      "untrackedRef"
      "version"
      "versionAtLeast"
      "versionAtMost"
      "versionOfTag"
    ];

  lib-surface-refuses-unlisted-names =
    !(builtins.tryEval (
      surface.select {
        audience = "packages";
        values = {
          notListed = 1;
        };
      }
    )).success;

  # A name the builder defines that is listed only for another set stops
  # evaluation instead of leaving the set without it.
  lib-surface-refuses-names-listed-for-other-sets =
    !(builtins.tryEval (
      surface.select {
        audience = "clusters";
        values = kixlib // {
          withMounts = 1;
        };
        own = {
          withMounts = 1;
        };
      }
    )).success;
}
