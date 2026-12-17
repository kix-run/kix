# Tests for `kix.run/holds-data`: the `holdsData` declaration on
# scope.mkCRD and scope.mkCRDRef, the mark built-in kinds get from their
# shape (`holdsDataOf`), the refusal of a kind declared without `holdsData`,
# and the build check that refuses a stateful package's custom resources
# that carry no declaration.

{
  lib,
  k8s,
  kixKeys,
  mkCluster,
  manifests,
  byName,
  evalFails,
  ...
}:

let
  # A package that declares a Gadget CRD and references a Widget CRD, with
  # `gadget` and `widget` merged into each declaration, and builds one of
  # each. `lifecycle` is the package's meta.lifecycle.
  gadgetsPackage =
    {
      gadget ? { },
      widget ? { },
      lifecycle ? null,
      # The part the package's root names. A claim builds only as the root.
      rootPart ? "gadgetCrd",
      extraParts ? _: { },
    }:
    {
      meta = {
        version = "test";
      }
      // lib.optionalAttrs (lifecycle != null) { inherit lifecycle; };
      build =
        { self, scope, ... }:
        {
          gadgetCrd = scope.mkCRD (
            {
              controller = null;
              spec = {
                group = "example.com";
                scope = "Namespaced";
                names = {
                  kind = "Gadget";
                  listKind = "GadgetList";
                  plural = "gadgets";
                  singular = "gadget";
                };
                versions = [
                  {
                    name = "v1";
                    served = true;
                    storage = true;
                    schema.openAPIV3Schema = {
                      type = "object";
                      x-kubernetes-preserve-unknown-fields = true;
                    };
                  }
                ];
              };
            }
            // gadget
          );
          widgetCrd = scope.mkCRDRef (
            {
              controller = null;
              group = "example.com";
              kind = "Widget";
              plural = "widgets";
              version = "v1";
            }
            // widget
          );
          gadgetCr = scope.mkCR self.gadgetCrd { name = "g"; };
          widgetCr = scope.mkCR self.widgetCrd { name = "w"; };
          root = self.${rootPart};
        }
        // extraParts scope;
    };

  build =
    pkg:
    mkCluster [
      {
        namespaces.app = { };
        instances.app.gadgets.package = pkg;
      }
    ];

  markOf = name: ms: ((byName name ms).metadata.annotations or { }).${kixKeys.holdsData} or null;

  builds = cluster: builtins.deepSeq (manifests cluster) true;

  declared = {
    gadget.holdsData = true;
    widget.holdsData = false;
  };
in
{
  # A declared kind's custom resources carry its answer as "true" or "false".
  holds-data-declared-crd =
    let
      ms = manifests (build (gadgetsPackage declared));
    in
    (markOf "g" ms == "true" && markOf "w" ms == "false")
    || throw "unexpected marks: g=${toString (markOf "g" ms)} w=${toString (markOf "w" ms)}";

  # Volume claims, volumes, and StatefulSets with claim templates are marked
  # "true". Other built-in kinds are left unmarked.
  holds-data-built-in-shapes =
    let
      of =
        apiVersion: kind: spec:
        k8s.holdsDataOf null { inherit apiVersion kind spec; };
      pvcCluster = build (gadgetsPackage {
        inherit (declared) gadget widget;
        rootPart = "claim";
        extraParts = scope: {
          claim = scope.mkResource {
            apiVersion = "v1";
            kind = "PersistentVolumeClaim";
            name = "data";
            spec = {
              accessModes = [ "ReadWriteOnce" ];
              resources.requests.storage = "1Gi";
            };
          };
          settings = scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "settings";
            extra.data.a = "b";
          };
        };
      });
      ms = manifests pvcCluster;
    in
    (
      of "v1" "PersistentVolumeClaim" { } == true
      && of "v1" "PersistentVolume" { } == true
      && of "apps/v1" "StatefulSet" { volumeClaimTemplates = [ { metadata.name = "data"; } ]; } == true
      && of "apps/v1" "StatefulSet" { volumeClaimTemplates = [ ]; } == null
      && of "apps/v1" "StatefulSet" { } == null
      && of "apps/v1" "Deployment" { } == null
      && of "v1" "Secret" { } == null
      &&
        k8s.holdsDataOf false {
          apiVersion = "example.com/v1";
          kind = "Gadget";
        } == false
      && markOf "data" ms == "true"
      && markOf "settings" ms == null
    )
    || throw "a built-in kind was marked wrongly";

  # A kind declared without `holdsData` fails to build, whatever the
  # package's lifecycle and whether or not a custom resource of it is built.
  # The same package with both kinds declared builds.
  holds-data-declaration-requires-it =
    let
      declarationOnly =
        part:
        build {
          meta.version = "test";
          build =
            { self, scope, ... }:
            {
              crd = part scope;
              root = self.crd;
            };
        };
      ref =
        extra: scope:
        scope.mkCRDRef (
          {
            controller = null;
            group = "example.com";
            kind = "Widget";
            plural = "widgets";
            version = "v1";
          }
          // extra
        );
    in
    (
      evalFails (build (gadgetsPackage { }))
      && evalFails (
        build (gadgetsPackage {
          inherit (declared) gadget;
        })
      )
      && evalFails (
        build (gadgetsPackage {
          inherit (declared) widget;
        })
      )
      && evalFails (declarationOnly (ref { }))
      && builds (
        declarationOnly (ref {
          holdsData = false;
        })
      )
      && builds (build (gadgetsPackage declared))
      && builds (build (gadgetsPackage (declared // { lifecycle = "stateful"; })))
    )
    || throw "a kind declared without holdsData built, or a declared one was refused";

  # The refusal carries its id, names the declaration and the kind, and says
  # what each answer means.
  holds-data-missing-message =
    let
      refusal = k8s.validateHoldsData {
        fail = args: args;
        declaredBy = "scope.mkCRD gadgets.example.com in app/gadgets";
        group = "example.com";
        kind = "Gadget";
        required = true;
      } null;
    in
    (
      refusal.id == "K0951"
      &&
        refusal.message
        == "scope.mkCRD gadgets.example.com in app/gadgets does not set holdsData for example.com/Gadget, so Kix rejected this CRD declaration. Kix uses holdsData to flag resources that store data before deleting or replacing them."
      && lib.hasInfix "Add holdsData = true when deleting a Gadget loses data" refusal.fix
      && lib.hasInfix "Add holdsData = false when it does not" refusal.fix
    )
    || throw "missing holdsData message: ${builtins.toJSON refusal}";

  # A custom `*.k8s.io` group, which earlier releases counted as built-in,
  # refuses with its own change id.
  holds-data-missing-in-custom-k8s-io-group =
    let
      refusal =
        group:
        k8s.validateHoldsData {
          fail = args: args;
          declaredBy = "scope.mkCRDRef";
          inherit group;
          kind = "BucketClaim";
          required = true;
        } null;
    in
    (
      (refusal "objectstorage.k8s.io").id == "K2286"
      && refusal "snapshot.storage.k8s.io" == null
      && refusal "storage.k8s.io" == null
    )
    || throw "custom *.k8s.io refusal: ${builtins.toJSON (refusal "objectstorage.k8s.io")}";

  # A custom resource built with scope.mkResource carries no declaration, even
  # when its kind's mkCRDRef has one, so a stateful package that renders one
  # is refused. In any other package it builds and stays unmarked.
  holds-data-stateful-refuses-raw-custom-resource =
    let
      withRaw =
        lifecycle:
        build (
          gadgetsPackage (
            declared
            // {
              inherit lifecycle;
              extraParts = scope: rec {
                probeCrd = scope.mkCRDRef {
                  controller = null;
                  group = "monitoring.example.com";
                  kind = "Probe";
                  plural = "probes";
                  version = "v1";
                  holdsData = false;
                };
                monitor = scope.mkResource {
                  apiVersion = "monitoring.example.com/v1";
                  kind = "Probe";
                  name = "probe";
                  spec = { };
                  requires = [ probeCrd ];
                };
              };
            }
          )
        );
    in
    (
      evalFails (withRaw "stateful")
      && builds (withRaw "ephemeral")
      && markOf "probe" (manifests (withRaw "ephemeral")) == null
    )
    || throw "a raw custom resource in a stateful package was not refused, or one in an ephemeral package was refused or marked";

  # A kind may answer per object with a function of the custom resource. Each
  # object carries its own answer, and a function that returns anything but
  # a boolean fails the build.
  holds-data-function-answers-per-object =
    let
      withGadgets =
        holdsData:
        build (gadgetsPackage {
          gadget = { inherit holdsData; };
          inherit (declared) widget;
        });
      perObject = build {
        meta.version = "test";
        build =
          { self, scope, ... }:
          {
            crd = scope.mkCRDRef {
              controller = null;
              group = "example.com";
              kind = "Widget";
              plural = "widgets";
              version = "v1";
              holdsData = cr: (cr.spec.keep or false);
            };
            kept = scope.mkCR self.crd {
              name = "kept";
              spec.keep = true;
            };
            plain = scope.mkCR self.crd { name = "plain"; };
            root = self.kept;
          };
      };
      ms = manifests perObject;
    in
    (
      markOf "kept" ms == "true"
      && markOf "plain" ms == "false"
      && evalFails (withGadgets (_: "yes"))
      && builds (withGadgets (_: true))
    )
    || throw "a holdsData function did not answer per object, or a non-boolean answer built";

  # `holdsData` is a boolean or a function.
  holds-data-rejects-non-boolean =
    (
      evalFails (build (gadgetsPackage (declared // { gadget.holdsData = "yes"; })))
      && evalFails (build (gadgetsPackage (declared // { widget.holdsData = 1; })))
      && builds (build (gadgetsPackage declared))
    )
    || throw "a non-boolean holdsData was accepted";

  # scope.mkResource takes no `holdsData`, for a built-in kind or a custom
  # one. It is declared per kind on mkCRD or mkCRDRef.
  holds-data-scope-mk-resource-refuses-it =
    let
      withPart =
        part:
        build (
          gadgetsPackage (
            declared
            // {
              extraParts = scope: rec {
                probeCrd = scope.mkCRDRef {
                  controller = null;
                  group = "monitoring.example.com";
                  kind = "Probe";
                  plural = "probes";
                  version = "v1";
                  holdsData = false;
                };
                extra = part probeCrd scope;
              };
            }
          )
        );
      configMap =
        args: _: scope:
        scope.mkResource (
          {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "settings";
            extra.data.a = "b";
          }
          // args
        );
      probe =
        args: probeCrd: scope:
        scope.mkResource (
          {
            apiVersion = "monitoring.example.com/v1";
            kind = "Probe";
            name = "probe";
            requires = [ probeCrd ];
          }
          // args
        );
      viaMkCR =
        args: probeCrd: scope:
        scope.mkCR probeCrd ({ name = "probe"; } // args);
    in
    (
      evalFails (
        withPart (configMap {
          holdsData = true;
        })
      )
      && builds (withPart (configMap { }))
      && evalFails (
        withPart (probe {
          holdsData = true;
        })
      )
      && builds (withPart (probe { }))
      && evalFails (
        withPart (viaMkCR {
          holdsData = true;
        })
      )
      && builds (withPart (viaMkCR { }))
    )
    || throw "scope.mkResource or mkCR accepted a holdsData argument, or refused an object without one";

  # Kinds in the groups whose kinds Kix knows (`core/api-groups.json`) take
  # their mark from their shape, so a declaration for one is refused,
  # `networking.k8s.io` included.
  holds-data-refuses-built-in-groups =
    let
      withRef =
        group: holdsData:
        build (
          gadgetsPackage (
            declared
            // {
              extraParts = scope: rec {
                ref = scope.mkCRDRef (
                  {
                    controller = null;
                    inherit group;
                    kind = "Snapshot";
                    plural = "snapshots";
                    version = "v1";
                  }
                  // lib.optionalAttrs (holdsData != null) { inherit holdsData; }
                );
                snapshot = scope.mkCR ref { name = "s"; };
              };
            }
          )
        );
      direct =
        apiVersion:
        k8s.mkResource {
          inherit apiVersion;
          kind = "Ingress";
          name = "i";
          namespace = "app";
          _crd = {
            declaredBy = "a test";
            holdsData = true;
          };
        };
      seals = r: (builtins.tryEval (builtins.deepSeq r.rawManifest true)).success;
    in
    (
      evalFails (withRef "snapshot.storage.k8s.io" true)
      && builds (withRef "snapshot.storage.k8s.io" null)
      && builds (withRef "snapshot.example.com" true)
      && !(seals (direct "networking.k8s.io/v1"))
      && !(seals (direct "apps/v1"))
      && seals (direct "example.com/v1")
    )
    || throw "holdsData was accepted for a built-in group, or refused for a custom one";

  # The group lists are shared with the CLI's `is_known_api`. A `*.k8s.io`
  # group that is neither built in nor a known CRD group is custom.
  holds-data-built-in-groups =
    (
      !(k8s.facts.isForeignGroup "v1")
      && !(k8s.facts.isForeignGroup "apps/v1")
      && !(k8s.facts.isForeignGroup "networking.k8s.io/v1")
      && !(k8s.facts.isForeignGroup "gateway.networking.k8s.io/v1")
      && !(k8s.facts.isForeignGroup "snapshot.storage.k8s.io/v1")
      && !(k8s.facts.isForeignGroup (import ../../core/annotations.nix).apiVersion)
      && k8s.facts.isForeignGroup "postgresql.cnpg.io/v1"
      && k8s.facts.isForeignGroup "extensions/v1beta1"
      && k8s.facts.isForeignGroup "objectstorage.k8s.io/v1alpha1"
      && k8s.facts.isForeignGroup "groupsnapshot.storage.k8s.io/v1beta1"
      && k8s.facts.isForeignGroup "metrics.k8s.io/v1beta1"
      && k8s.facts.isBuiltinGroup ""
      && !(k8s.facts.isBuiltinGroup "gateway.networking.k8s.io")
    )
    || throw "isForeignGroup drew the built-in boundary wrongly";
}
