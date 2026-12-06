# Tests for `replaceOnChange`: the fields of a custom kind whose change makes
# a deploy replace the object, declared on scope.mkCRD, scope.mkCRDRef, and
# the `kinds` argument of importChart, and the VolumeSnapshot rows Kix keeps
# for a built-in kind.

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
  crdSpec = {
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

  # A package that declares a Gadget CRD and references a Widget CRD, with
  # `gadget` and `widget` merged into each declaration, and builds one of
  # each.
  package =
    {
      gadget ? { },
      widget ? { },
      widgetGroup ? "example.com",
    }:
    {
      meta.version = "test";
      build =
        { self, scope, ... }:
        {
          gadgetCrd = scope.mkCRD (
            {
              spec = crdSpec;
              holdsData = true;
              controller = null;
            }
            // gadget
          );
          widgetCrd = scope.mkCRDRef (
            {
              group = widgetGroup;
              kind = "Widget";
              plural = "widgets";
              version = "v1";
              controller = null;
            }
            // lib.optionalAttrs (widgetGroup == "example.com") { holdsData = false; }
            // widget
          );
          gadgetCr = scope.mkCR self.gadgetCrd {
            name = "g";
            spec.size = "1Gi";
          };
          widgetCr = scope.mkCR self.widgetCrd {
            name = "w";
            labels."app.kubernetes.io/version" = "1.2.3";
          };
          root = self.gadgetCrd;
        };
    };

  build =
    pkg:
    mkCluster [
      {
        namespaces.app = { };
        instances.app.gadgets.package = pkg;
      }
    ];

  recordOf =
    name: ms:
    let
      note = ((byName name ms).metadata.annotations or { }).${kixKeys.fixedFields} or null;
    in
    if note == null then null else builtins.fromJSON note;

  # A chart that ships the Widget CRD and renders one Widget of its own.
  chartObjects = [
    {
      apiVersion = "apiextensions.k8s.io/v1";
      kind = "CustomResourceDefinition";
      metadata.name = "widgets.example.com";
      spec = {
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
    }
    {
      apiVersion = "example.com/v1";
      kind = "Widget";
      metadata.name = "chart-own";
      spec.size = "1Gi";
    }
  ];

  # The same chart, which also ships and renders a Widget of another API
  # group.
  twoGroupObjects = chartObjects ++ [
    (
      let
        crd = builtins.head chartObjects;
      in
      crd
      // {
        metadata.name = "widgets.other.example.org";
        spec = crd.spec // {
          group = "other.example.org";
        };
      }
    )
    {
      apiVersion = "other.example.org/v1";
      kind = "Widget";
      metadata.name = "other-group";
    }
  ];

  chartPackage = chartPackageOf chartObjects "Widget";

  # A cluster with a chart that ships the Widget CRD of example.com and
  # renders a Widget of other.example.org without shipping that CRD. The
  # package declares the other CRD with scope.mkCRDRef, as one installed
  # outside the chart, and replaces the rendered object with one built from
  # it.
  renderedOtherCluster =
    kinds:
    build {
      meta.version = "test";
      build =
        { scope, ... }:
        let
          helm = import ../../helm.nix {
            inherit lib;
            readRender =
              _:
              chartObjects
              ++ [
                {
                  apiVersion = "other.example.org/v1";
                  kind = "Widget";
                  metadata.name = "other-group";
                }
              ];
          };
          otherRef = scope.mkCRDRef {
            group = "other.example.org";
            kind = "Widget";
            plural = "widgets";
            version = "v1";
            holdsData = false;
            controller = null;
          };
          imported = helm.importChart {
            chart = "/nix/store/00000000000000000000000000000000-chart";
            inherit scope kinds;
            releaseName = "stub";
          };
          resources = imported.replaceResource "Widget" "other-group" (
            scope.mkCR otherRef { name = "other-group"; }
          );
        in
        resources.mkParts {
          root = resources.get "Widget" "chart-own";
          extraParts = {
            made = scope.mkCR resources.crds.Widget {
              name = "from-handle";
              spec.size = "2Gi";
            };
            inherit otherRef;
          };
        };
    };

  # A package that imports a chart rendering `objects` and builds a custom
  # resource from the CRD handle `crds.${handle}`.
  chartPackageOf = objects: handle: kinds: {
    meta.version = "test";
    build =
      { scope, ... }:
      let
        helm = import ../../helm.nix {
          inherit lib;
          readRender = _: objects;
        };
        resources = helm.importChart {
          chart = "/nix/store/00000000000000000000000000000000-chart";
          inherit scope kinds;
          releaseName = "stub";
        };
      in
      resources.mkParts {
        root = resources.get "Widget" "chart-own";
        extraParts.made = scope.mkCR resources.crds.${handle} {
          name = "from-handle";
          spec.size = "2Gi";
        };
      };
  };
in
{
  # A declared field is recorded on every custom resource of the kind, and
  # a kind that holds data records that a replace loses it. A key with a
  # dot in it is named as a list of keys.
  replace-on-change-recorded-on-each-custom-resource =
    let
      ms = manifests (
        build (package {
          gadget.replaceOnChange = [ "spec" ];
          widget.replaceOnChange = [
            [
              "metadata"
              "labels"
              "app.kubernetes.io/version"
            ]
          ];
        })
      );
      gadget = recordOf "g" ms;
      widget = recordOf "w" ms;
    in
    (
      builtins.attrNames gadget.fields == [ "spec" ]
      && gadget.fields.spec.owned == "none"
      && (gadget.losesData or false)
      && builtins.attrNames widget.fields == [ "metadata.labels.app.kubernetes.io/version" ]
      && !(widget ? losesData)
    )
    || throw "records: ${builtins.toJSON { inherit gadget widget; }}";

  # A kind that declares no field carries no record.
  replace-on-change-absent-means-no-record =
    let
      ms = manifests (build (package { }));
    in
    (recordOf "g" ms == null && recordOf "w" ms == null) || throw "a record without a declaration";

  # An entry that is not a field path, and any entry for a built-in group,
  # stop the build.
  replace-on-change-refuses-wrong-declarations =
    evalFails (
      build (package {
        gadget.replaceOnChange = [ "" ];
      })
    )
    && evalFails (
      build (package {
        gadget.replaceOnChange = [ 3 ];
      })
    )
    && evalFails (
      build (package {
        gadget.replaceOnChange = "spec";
      })
    )
    && evalFails (
      build (package {
        widgetGroup = "snapshot.storage.k8s.io";
        widget.replaceOnChange = [ "spec" ];
      })
    );

  # Kix records the source of a VolumeSnapshot and a VolumeSnapshotContent,
  # counts both as holding data, and a content keeps its snapshot unless
  # its deletionPolicy is Delete.
  replace-on-change-volume-snapshots-are-built-in =
    let
      snapshot = {
        apiVersion = "snapshot.storage.k8s.io/v1";
        kind = "VolumeSnapshot";
        spec.source.persistentVolumeClaimName = "data";
      };
      content = policy: {
        apiVersion = "snapshot.storage.k8s.io/v1";
        kind = "VolumeSnapshotContent";
        spec = {
          deletionPolicy = policy;
          source.snapshotHandle = "h";
        };
      };
      record = k8s.kindFacts.fixedFieldsOf;
    in
    (
      builtins.attrNames (record snapshot).fields == [ "spec.source" ]
      && (record snapshot).losesData
      && (record (content "Delete")).losesData
      && !((record (content "Retain")) ? losesData)
      && k8s.kindFacts.holdsData snapshot == true
      && k8s.kindFacts.holdsData (content "Retain") == true
    )
    || throw "snapshot records: ${builtins.toJSON (record snapshot)}";

  # `kinds` on importChart answers for the handle's custom resources and for
  # the chart's own objects of the kind.
  replace-on-change-chart-kinds-apply-to-handle-and-chart-output =
    let
      ms = manifests (
        build (chartPackage {
          Widget = {
            holdsData = true;
            replaceOnChange = [ "spec" ];
          };
        })
      );
      mark = name: (byName name ms).metadata.annotations.${kixKeys.holdsData} or null;
    in
    (
      mark "chart-own" == "true"
      && mark "from-handle" == "true"
      && builtins.attrNames (recordOf "chart-own" ms).fields == [ "spec" ]
      && (recordOf "from-handle" ms).losesData
    )
    || throw "chart kinds were not applied";

  # A kind the chart neither ships nor renders, and an unknown argument,
  # stop the build.
  replace-on-change-chart-kinds-refuse-unknown =
    evalFails (
      build (chartPackage {
        Gizmo.holdsData = true;
      })
    )
    && evalFails (
      build (chartPackage {
        Widget.holdsDataa = true;
      })
    );

  # A chart with the kind Widget in two API groups takes a `kinds` entry
  # per group, keyed `"<group>/<Kind>"`, and offers a CRD handle per group
  # under the same keys. A bare `Widget` there, in `kinds` or `crds`, a
  # group the chart does not have, and two keys for one kind stop the build.
  replace-on-change-chart-kinds-keyed-by-group =
    let
      ms = manifests (
        build (
          chartPackageOf twoGroupObjects "example.com/Widget" {
            "example.com/Widget".holdsData = true;
            "other.example.org/Widget".holdsData = false;
          }
        )
      );
      mark = name: (byName name ms).metadata.annotations.${kixKeys.holdsData} or null;
    in
    (
      mark "chart-own" == "true"
      && mark "from-handle" == "true"
      && mark "other-group" == "false"
      && evalFails (
        build (
          chartPackageOf twoGroupObjects "example.com/Widget" {
            Widget.holdsData = true;
          }
        )
      )
      && evalFails (
        build (
          chartPackageOf twoGroupObjects "Widget" {
            "example.com/Widget".holdsData = true;
            "other.example.org/Widget".holdsData = false;
          }
        )
      )

      && evalFails (
        build (chartPackage {
          "other.example.org/Widget".holdsData = true;
        })
      )
      && evalFails (
        build (chartPackage {
          Widget.holdsData = true;
          "example.com/Widget".holdsData = true;
        })
      )
    )
    || throw "chart kinds keyed by group: ${
      builtins.toJSON (
        map mark [
          "chart-own"
          "from-handle"
          "other-group"
        ]
      )
    }";

  # `crds` holds only the CRDs the chart ships, so a kind the chart renders
  # in a second group without shipping its CRD leaves `crds.Widget`
  # unambiguous. `kinds` covers rendered kinds too, so a bare `Widget` there
  # is still refused.
  replace-on-change-chart-crds-ignore-rendered-groups =
    let
      ms = manifests (renderedOtherCluster {
        "example.com/Widget".holdsData = true;
      });
      mark = name: (byName name ms).metadata.annotations.${kixKeys.holdsData} or null;
    in
    (
      mark "from-handle" == "true"
      && evalFails (renderedOtherCluster {
        Widget.holdsData = true;
      })
    )
    || throw "chart crds with a rendered second group: ${builtins.toJSON (mark "from-handle")}";
}
