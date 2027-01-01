# Tests for the refusal of a manifest field that `//` sets on a built object
# (kix/lib/eval/edited-parts.nix).

{
  lib,
  mkCluster,
  evalFails,
  manifests,
  ofKind,
  kixlib,
  ...
}:

let
  package =
    { ... }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        {
          config = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "app-config";
            extra.data.colour = "red";
          };
          web = scope.mkDeployment {
            name = "app";
            spec = {
              replicas = 1;
              selector.matchLabels = scope.selectorLabels;
              template.spec.containers = [
                {
                  name = "main";
                  image = "registry.example.com/app:1.0.0";
                }
              ];
            };
          };
          nested.deep = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "app-deep";
          };
          root = self.web;
        };
    };

  cluster =
    overlay:
    mkCluster [
      {
        instances.apps.app = {
          inherit package;
          partsOverlays = [ overlay ];
        };
      }
    ];
  refused = change: evalFails (cluster (_scope: _self: change));
in
{
  # A field the manifest has, one it lacks, a changed name, a part in a
  # folder, and the root object.
  parts-overlay-edits-of-a-built-object-fail =
    refused (base: {
      web = base.web // {
        spec = lib.recursiveUpdate base.web.rawManifest.spec { replicas = 2; };
      };
    })
    && refused (base: {
      config = base.config // {
        data.colour = "blue";
      };
    })
    && refused (base: {
      config = base.config // {
        binaryData.b = "";
      };
    })
    && refused (base: {
      config = base.config // {
        name = "other";
      };
    })
    && refused (base: {
      nested.deep = base.nested.deep // {
        metadata.labels.a = "b";
      };
    })
    && refused (base: {
      root = base.root // {
        spec = { };
      };
    });

  # An overlay may set what other packages read, and build an object again.
  parts-overlay-may-set-out-and-rebuild =
    let
      c = cluster (
        scope: _self: base: {
          config = base.config // {
            out = base.config.out // {
              colour = "red";
            };
          };
          web = scope.mkDeployment {
            inherit (base.web.rawManifest.metadata) name;
            spec = lib.recursiveUpdate base.web.rawManifest.spec {
              template.spec.priorityClassName = kixlib.untrackedRef "high";
            };
          };
        }
      );
      web = builtins.head (ofKind "Deployment" (manifests c));
    in
    web.spec.template.spec.priorityClassName == "high"
    || throw "the rebuilt Deployment lost the change: ${builtins.toJSON web}";
}
