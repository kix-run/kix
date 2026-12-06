# Tests for `whenRemoved = "keep"`: the builder argument that leaves an
# object on the cluster when it leaves the build, written as the build-only
# annotation `kix.run/when-removed`.

{
  kixKeys,
  mkCluster,
  manifests,
  byName,
  evalFails,
  ...
}:

let
  package = whenRemoved: {
    meta = {
      version = "test";
      unsafe = [ ];
    };
    build =
      { self, scope, ... }:
      {
        settings = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "settings";
          extra.data.a = "b";
          inherit whenRemoved;
        };
        widgetCrd = scope.mkCRDRef {
          group = "example.com";
          kind = "Widget";
          plural = "widgets";
          version = "v1";
          holdsData = false;
          controller = null;
        };
        widget = scope.mkCR self.widgetCrd {
          name = "w";
          inherit whenRemoved;
        };
        root = self.settings;
      };
  };

  build =
    pkg:
    mkCluster [
      {
        namespaces.app = { };
        instances.app.settings.package = pkg;
      }
    ];

  markOf = name: ms: ((byName name ms).metadata.annotations or { }).${kixKeys.whenRemoved} or null;
in
{
  # `whenRemoved = "keep"` on scope.mkResource and scope.mkCR writes the
  # mark, and an object without it carries none.
  when-removed-keep-is-written =
    let
      kept = manifests (build (package "keep"));
      plain = manifests (build (package null));
    in
    (
      markOf "settings" kept == "keep"
      && markOf "w" kept == "keep"
      && markOf "settings" plain == null
      && markOf "w" plain == null
    )
    || throw "marks: ${toString (markOf "settings" kept)} ${toString (markOf "w" kept)}";

  # Any other value stops the build.
  when-removed-refuses-other-values =
    evalFails (build (package "delete")) && evalFails (build (package true));
}
