# Tests for `deps.<arg>.instanceOf` and `deps.<arg>.contract`
# (eval/dependency-checks.nix), in which a package says what a dependency must
# be.

{
  lib,
  mkCluster,
  manifests,
  ofKind,
  evalFails,
  kixlib,
  eval,
  ...
}:

let
  helpers = import ../caught.nix { inherit lib; };
  inherit (import ../source-lines.nix { inherit lib; }) nixFiles;

  # Return the `out` of a dependency that publishes `out` and must be as
  # `declared` says, or the error.
  readAs =
    declared: out:
    ((helpers.caught ../../eval/dependency-checks.nix { inherit lib; }).checkDependency {
      scope.fail = e: {
        out.refused = e;
        refused = e;
      };
      enrichment.operator = declared;
    } "operator" { inherit out; }).out;
  read =
    out: instanceOf:
    readAs {
      instanceOf = {
        package = "experimental.db-operator";
        reads = [ "crds.Database" ];
      }
      // instanceOf;
    } out;

  otlp = kixlib.contracts.experimental.otlpEndpoint;
  noContract = (readAs { contract = otlp; } { other = "42"; }).refused;

  published = {
    crds.Database = { };
    release = "v2.23.4";
  };
  missing = (read { crds.User = { }; } { otherwise = "Or use an import."; }).refused;
  older = (read published { release = "2.22"; }).refused;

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

  configMap =
    scope: name:
    scope.mkResource {
      apiVersion = "v1";
      kind = "ConfigMap";
      inherit name;
    };
  # A cluster with a package that holds `redis` to its contract, publishes
  # `out.port`, and renders nothing from the dependency.
  redisConsumerWith =
    redis:
    mkCluster [
      {
        instances.app.redis = redis;
        instances.app.consumer.package = {
          meta.version = "test";
          deps.redis.contract = kixlib.contracts.redis;
          build =
            {
              self,
              scope,
              redis,
              ...
            }:
            {
              cm = configMap scope "consumer";
              root = {
                resource = self.cm;
                out = {
                  port = "6379";
                  seen = redis.out.host;
                };
              };
            };
        };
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

  # The contract's own message comes when the build reads the dependency, and
  # names the dependency as the package calls it.
  dependency-contract-comes-before-the-read =
    (
      noContract.dependency == "operator"
      && lib.hasInfix "does not satisfy the ${otlp.name} contract" noContract.message
    )
    || throw "deps.<arg>.contract: ${builtins.toJSON noContract}";

  # An import that breaks the contract is refused also when the build reads
  # nothing of it.
  dependency-contract-holds-unread =
    let
      withPort =
        port:
        redisConsumerWith {
          package = eval.mkImport {
            out = {
              host = "redis.example.com";
              inherit port;
            };
          };
        };
    in
    (!evalFails (withPort "6379") && evalFails (withPort 6379))
    || throw "a broken contract passes when nothing reads the dependency";

  # Two instances may each compute a field from the other's `out`.
  dependency-contract-lets-instances-read-each-other =
    !evalFails (redisConsumerWith {
      package = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            consumer,
            ...
          }:
          {
            cm = configMap scope "redis";
            root = {
              resource = self.cm;
              out = {
                host = "redis.app.svc";
                inherit (consumer.out) port;
              };
            };
          };
      };
    })
    || throw "a contract stops two instances that read each other";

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
}
