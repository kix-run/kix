# Tests for `kix.run/inverse-deps` on a PackageInstance: it lists the parts
# that reference the package's forward closure and leaves out import
# markers, which Kix never applies.

{
  lib,
  kixKeys,
  mkCluster,
  baseInstances,
  manifests,
  ofKind,
  byName,
  ...
}:

let
  package = {
    meta.version = "test";
    build =
      { self, scope, ... }:
      {
        main = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "main";
        };
        # Reads root, and nothing in root's closure reads it.
        after = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "after";
          data.main = self.main.out.name;
        };
        db = scope.mkServiceRef {
          name = "db";
          selector.app = "db";
          ports = [
            {
              name = "pg";
              port = 5432;
            }
          ];
          requires = [ self.main ];
        };
        root = self.main;
      };
  };

  record = byName "inverse" (
    ofKind "PackageInstance" (
      manifests (mkCluster [
        baseInstances
        { instances.appns.inverse.package = package; }
      ])
    )
  );
  listed = lib.splitString "," (record.metadata.annotations.${kixKeys.inverseDeps} or "");
in
{
  instance-inverse-deps-skip-import-markers =
    (
      builtins.elem "ConfigMap/after" listed && !(builtins.any (lib.hasPrefix "PackageInstance/") listed)
    )
    || throw "inverse-deps: ${builtins.toJSON listed}";
}
