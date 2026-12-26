# Tests for `dataVersion`: the builder argument that names the version the
# data of an object belongs to, written as `kix.run/data-version`.

{
  kixlib,
  kixKeys,
  mkCluster,
  manifests,
  byName,
  evalFails,
  ...
}:

let
  package = dataVersion: {
    meta = {
      version = "test";
    };
    build =
      { self, scope, ... }:
      {
        widgetCrd = scope.mkCRDRef {
          group = "example.com";
          kind = "Widget";
          plural = "widgets";
          version = "v1";
          holdsData = true;
          controller = null;
        };
        widget = scope.mkCR self.widgetCrd {
          name = "w";
          inherit dataVersion;
        };
        statefulSet = scope.mkStatefulSet {
          name = "db";
          spec = {
            replicas = 1;
            selector.matchLabels = scope.selectorLabels;
            template.spec.containers = [
              {
                name = "db";
                image = "example.com/db:9.2.2";
              }
            ];
          };
          inherit dataVersion;
        };
        root = self.statefulSet;
      };
  };

  build =
    pkg:
    mkCluster [
      {
        namespaces.app = { };
        instances.app.db.package = pkg;
      }
    ];

  markIn = metadata: (metadata.annotations or { }).${kixKeys.dataVersion} or null;
  markOf = name: ms: markIn (byName name ms).metadata;
in
{
  # The mark is on the object itself and never on the pod template, so a
  # changed version restarts nothing by itself. Null writes no mark.
  data-version-is-written-on-the-object =
    let
      versioned = manifests (build (package "9.2"));
      plain = manifests (build (package null));
      template = (byName "db" versioned).spec.template.metadata or { };
    in
    (
      markOf "w" versioned == "9.2"
      && markOf "db" versioned == "9.2"
      && markIn template == null
      && markOf "w" plain == null
      && markOf "db" plain == null
    )
    || throw "marks: ${toString (markOf "w" versioned)} ${toString (markOf "db" versioned)}";

  # A value a deploy cannot compare stops the build.
  data-version-refuses-other-values =
    builtins.all (v: evalFails (build (package v))) [
      "latest"
      "v9.2"
      "9.x"
      ""
      9
    ]
    && !(evalFails (build (package "4.4-IV2")));

  # `kix.image.minorVersion` reads the major and minor numbers of the tag.
  image-minor-version =
    let
      of = tag: kixlib.image.minorVersion { inherit tag; };
    in
    of "9.2.2-alpine" == "9.2"
    && of "v26.8.72.6" == "26.8"
    && of "latest" == null
    && of "9" == null
    && kixlib.image.minorVersion { } == null;
}
