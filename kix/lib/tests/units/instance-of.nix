# Tests for `deps.<arg>.instanceOf` (eval/instance-of.nix), in which a package
# says which package a dependency must be an instance of. A source test
# refuses the same check written by hand in a package.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  evalFails,
  eval,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  inherit (import ../source-lines.nix { inherit lib; }) nixFiles code;

  # Return the `out` of a dependency that publishes `out`, or the error.
  read =
    out: instanceOf:
    let
      checked = (helpers.caught ../../eval/instance-of.nix { inherit lib; }).checkInstanceOf {
        scope.fail = e: { refused = e; };
        enrichment.operator.instanceOf = {
          package = "experimental.db-operator";
          reads = [ "crds.Database" ];
        }
        // instanceOf;
      } "operator" { inherit out; };
    in
    checked.out;

  published = {
    crds.Database = { };
    release = "v2.23.4";
  };
  missing = (read { crds.User = { }; } { otherwise = "Or use an import."; }).refused;
  older = (read published { release = "2.22"; }).refused;

  # A test of these fields asks which package a dependency is.
  guess = ".*(\\.out \\? (crds|operandSelectors?|release)|\\.out\\.crds or |\\.crds\\.[A-Za-z]+ or \\().*";
  guesses = lib.concatMap (
    file:
    lib.concatLists (
      lib.imap1 (
        n: line: lib.optional (builtins.match guess (code line) != null) "${toString file}:${toString n}"
      ) (lib.splitString "\n" (builtins.readFile file))
    )
  ) (nixFiles ../../../packages);

  # The packages that `instanceOf` declarations name, on the line after.
  named = lib.concatMap (
    file:
    map builtins.head (
      builtins.filter builtins.isList (
        builtins.split "instanceOf = \\{\n *package = \"([^\"]*)\";" (builtins.readFile file)
      )
    )
  ) (nixFiles ../../../packages);
  exists =
    package:
    builtins.pathExists (
      ../../../packages
      + "/${
        lib.replaceStrings [ "." ] [ "/" ] (
          if lib.hasInfix "." package then package else "stable.${package}"
        )
      }"
    );

  consumer = {
    meta.version = "test";
    deps.provider.instanceOf = {
      package = "experimental.db-operator";
      reads = [ "answer" ];
    };
    build =
      {
        self,
        scope,
        provider,
        ...
      }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "consumer";
          extra.data.answer = provider.out.answer;
        };
        root = self.cm;
      };
  };
  clusterWith =
    out:
    mkCluster [
      {
        instances.app.provider = {
          package = eval.mkImport { inherit out; };
          aliases = [ "provider" ];
        };
        instances.app.consumer.package = consumer;
      }
    ];
in
{
  instance-of-check =
    (
      read published { } == published
      && read published { release = "2.23"; } == published
      && read (removeAttrs published [ "release" ]) { release = "2.23"; } ? crds
      && missing.dependency == "operator"
      && lib.hasInfix "out.crds.Database" missing.message
      && lib.hasInfix "not an instance of db-operator" missing.message
      &&
        missing.fix
        == "Set deps.operator = ref.<namespace>.<instance> to an instance of packages.experimental.db-operator. Or use an import."
      && lib.hasInfix "runs release v2.23.4" older.message
      && lib.hasInfix "for release 2.22" older.message
    )
    || throw "instanceOf: ${builtins.toJSON { inherit missing older; }}";

  # An instance of any package passes when it publishes what is read.
  instance-of-in-a-cluster =
    (
      builtins.length (
        ofKind "ConfigMap" (
          manifests (clusterWith {
            answer = "42";
          })
        )
      ) == 1
      && evalFails (clusterWith {
        other = "42";
      })
    )
    || throw "deps.<arg>.instanceOf is not applied when a cluster is built";

  # The error tells the user to use this package, so it has to exist.
  instance-of-names-a-package =
    (builtins.length named > 30 && builtins.all exists named)
    || throw "deps.<arg>.instanceOf names packages that do not exist: ${
      toString (builtins.filter (p: !(exists p)) named)
    }";

  instance-of-not-by-hand =
    guesses == [ ]
    || throw "declare deps.<arg>.instanceOf instead of testing a field of the dependency at: ${builtins.concatStringsSep ", " guesses}";
}
