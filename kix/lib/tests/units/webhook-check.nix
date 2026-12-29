# Tests for `kix.webhookCheck` (vocab/webhook-check.nix). The units of the
# operators that use it test the rendered Job. A source test refuses the same
# Job written by hand in a package.

{
  lib,
  kixlib,
  mkCluster,
  manifests,
  evalFails,
  ...
}:

let
  inherit (import ../source-lines.nix { inherit lib; }) nixFiles code;

  # stackgres-operator checks that the answer carries the webhook's
  # annotation, which needs a script.
  byScript = "stackgres-operator/default.nix";

  handWritten = lib.concatMap (
    file:
    lib.optional (
      !(lib.hasSuffix byScript (toString file))
      && lib.any (line: lib.hasInfix "--dry-run=server" (code line)) (
        lib.splitString "\n" (builtins.readFile file)
      )
    ) (toString file)
  ) (nixFiles ../../../packages);

  crdSpec = {
    group = "example.com";
    names = {
      kind = "Widget";
      plural = "widgets";
    };
    scope = "Namespaced";
    versions = [
      {
        name = "v1";
        served = true;
        storage = true;
        schema.openAPIV3Schema.type = "object";
      }
    ];
  };
  # A cluster with an operator that checks what `objects` returns for its
  # parts.
  clusterWith =
    objects:
    mkCluster [
      {
        instances.op.op.package =
          { scope, ... }:
          {
            meta.version = "test";
            options.webhookCheck = kixlib.options.webhookCheck;
            build = [
              (
                { self, ... }:
                {
                  crd = scope.mkCRD {
                    spec = crdSpec;
                    holdsData = false;
                    controller = null;
                  };
                  ref = scope.mkCRDRef {
                    group = "example.com";
                    kind = "Gadget";
                    plural = "gadgets";
                    version = "v1";
                    holdsData = false;
                    controller = null;
                  };
                  root = self.crd;
                }
              )
              (kixlib.webhookCheck {
                objects = { self, ... }: objects self;
                rerunOn = _: { };
              })
            ];
          };
      }
    ];
  widget = self: {
    inherit (self) crd;
    spec = { };
  };
  refused = {
    none = _: [ ];
    twice = self: [
      (widget self)
      (widget self)
    ];
    reference = self: [
      {
        crd = self.ref;
        spec = { };
      }
    ];
  };
  jobs = objects: builtins.filter (m: m.kind == "Job") (manifests (clusterWith objects));
in
{
  # The Job tries one object of each kind, of a CRD that the package builds.
  webhook-check-objects =
    (
      builtins.length (jobs (self: [ (widget self) ])) == 1
      && builtins.all (objects: evalFails (clusterWith objects)) (builtins.attrValues refused)
    )
    || throw "kix.webhookCheck accepts: ${
      toString (builtins.attrNames (lib.filterAttrs (_: o: !(evalFails (clusterWith o))) refused))
    }";

  webhook-check-not-by-hand =
    handWritten == [ ]
    || throw "use kix.webhookCheck instead of a dry-run Job written by hand in: ${builtins.concatStringsSep ", " handWritten}";
}
