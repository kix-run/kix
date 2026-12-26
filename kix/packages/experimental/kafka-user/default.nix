# kafka-user: one login on a `kafka-cluster` Kafka for one application, with
# permissions for the topics you name and for nothing else. An application depends
# on this package, never on the Kafka itself.
#
# How it works:
#   1. `credentials`, a Secret in this (the application's) namespace with the
#      keys `username` and `password`.
#   2. `serverPassword`, the same password in the Kafka's namespace, where
#      Strimzi's user operator reads it.
#   3. `user`, a kafka.strimzi.io KafkaUser in the Kafka's namespace. The user
#      operator sets the password and the permissions in Kafka.
#
# Dependencies:
#   kafkaCluster (required)   a kafka-cluster instance.
#   password (required)       the user's password, a secret with the key
#                             `password` in this instance's namespace. Use only
#                             letters, digits, `.`, `_`, `~`, and `-`, because
#                             Java applications put it in quotes in
#                             `sasl.jaas.config`.
#
# Where the password comes from decides what the package renders:
#
# - A `packages.secret` with a SOPS `source`: the package renders the Secrets in
#   both namespaces from that file, and the deploy fills them.
# - Any other secret (such as `packages.secret-ref`): the package renders
#   neither. The dependency is the credentials Secret, so it must also hold
#   `username`, equal to `user`. The site writes the password into the Kafka's
#   namespace too, as the Secret `<namespace>.<instance>-kafka-password` with the
#   key `password`, and the deploy waits for it.
#
# Minimal instance, beside an app that takes the `kafka` dependency:
#
#   shop-kafka = {
#     package = packages.experimental.kafka-user;
#     config = {
#       topics.orders.access = [ "read" "write" ];
#       consumerGroups.shop = { };
#     };
#     deps.kafkaCluster = ref.data.events;
#     deps.password = ref.shop.shop-kafka-password;
#   };
#   shop-kafka-password = {
#     package = packages.secret;
#     config = {
#       source = ./secrets/shop-kafka.sops.yaml;   # holds `password`
#       keys = [ "password" ];
#     };
#   };
#
# Topic names: the keys of `topics` are plain names, because a topic can come from
# outside Kix. `ref.shop.orders.out.name` does not work as a key. A misspelled name
# builds, and Kafka then refuses the application. To write a name only once, keep
# it in a `let` of the cluster definition, and use it both for `name` of the
# kafka-topic and as the key here.
#
# Permissions: `read` on a topic lets the application consume it, for which it
# also needs its consumer group. `write` lets it produce. `manage` lets it
# create, change, and delete the topic, which Kafka Streams needs for its own
# topics. An application that uses transactions also names its transactional IDs.
#
# Changing the password: with a SOPS file, change it there and deploy. The user
# operator sets the new password, and applications restart after that when their
# package puts `out.credentials.out.contentHash` in an annotation of the pods.
# Kafka closes no open connection, so an application that does not restart goes on
# for a while, and then its next connection is refused. With another secret, change
# both Secrets, and restart the applications. The user operator reads the new one
# within two minutes.
#
# Removing the instance deletes the user and its permissions. Topics, messages,
# and the offsets of consumer groups stay.
#
# One instance for each user: two instances that name the same user on one Kafka
# fail the build, because each would set its own password.
#
# The user operator also writes a Secret
# `<kafka>-user-<user>` with the password into the Kafka's namespace. Nothing
# reads it.
#
# `out` is the `kafka` contract (`kix.contracts.experimental.kafka`):
#   out.bootstrapServers   with an edge to the KafkaUser, so an application
#                          starts after its login works.
#   out.securityProtocol   "SASL_SSL".
#   out.saslMechanism      "SCRAM-SHA-512".
#   out.credentials        the Secret with `username` and `password`.
#   out.caCertificate      the CA certificates to trust, as PEM text.
#   out.version            the Kafka version.
#
# Limits: password logins only, no client certificates.
#
# root = the credentials Secret.

{
  scope,
  lib,
  kix,
}:

let
  name = scope.instanceName;
  ns = scope.namespaceName;

  contract = kix.contracts.experimental.kafka;

  # A Kafka is shared across namespaces, so the name carries the namespace.
  # Neither part can hold a dot, so no two instances get the same name.
  defaultUser = "${ns}.${name}";

  # The Secret beside the Kafka carries both parts too, joined by a dot for the
  # same reason.
  passwordName = "${defaultUser}-kafka-password";

  match = lib.mkOption {
    type = lib.types.enum [
      "literal"
      "prefix"
    ];
    default = "literal";
    description = "`literal` means exactly this name. `prefix` means every name that starts with it.";
  };

  # The operations Kafka checks for each kind of access. `Read` and `Write`
  # include `Describe`.
  operationsOf = {
    read = [ "Read" ];
    write = [ "Write" ];
    manage = [
      "Alter"
      "AlterConfigs"
      "Create"
      "Delete"
      "Describe"
      "DescribeConfigs"
    ];
  };

  aclsOf =
    type: operations: entries:
    lib.mapAttrsToList (resource: entry: {
      type = "allow";
      resource = {
        inherit type;
        name = resource;
        patternType = entry.match;
      };
      operations = operations entry;
      host = "*";
    }) entries;
in
{
  meta = {
    name = "kafka-user";
    description = "A login on a kafka-cluster Kafka with permissions for named topics, credentials in the application's namespace";
    owner = "platform";
    scope = "namespace";
    lifecycle = "stateful";
    defaultAliases = [ contract.alias ];
  };

  assertions =
    { config, ... }:
    let
      wildcards = builtins.filter (n: n == "*") (
        builtins.attrNames config.topics
        ++ builtins.attrNames config.consumerGroups
        ++ builtins.attrNames config.transactionalIds
      );
    in
    [
      {
        assertion = builtins.stringLength config.user <= 63;
        option = "user";
        message = "The Kafka user would be named \"${config.user}\", which is ${toString (builtins.stringLength config.user)} characters. This package allows at most 63.";
        fix = "Set user to a shorter name.";
      }
      {
        assertion =
          config.topics != { }
          || config.consumerGroups != { }
          || config.transactionalIds != { }
          || config.extraAcls != [ ];
        option = "topics";
        message = "This instance gives its Kafka user no permissions, so Kafka would refuse everything the application asks for.";
        fix = "Name the topics the application uses, such as topics.orders.access = [ \"read\" ].";
      }
      {
        assertion = wildcards == [ ];
        option = "topics";
        message = "An entry of topics, consumerGroups, or transactionalIds is named \"*\", which would give the application every one on the Kafka cluster.";
        fix = "Name each one the application uses, or a shared start of their names with match = \"prefix\".";
      }
    ];

  options = {
    user = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?([.][a-z0-9]([-a-z0-9]*[a-z0-9])?)*";
      default = defaultUser;
      defaultText = lib.literalExpression ''"<namespace>.<instance>"'';
      description = "Username on the Kafka cluster, at most 63 characters. No other instance on that Kafka may use it.";
    };

    topics = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            access = lib.mkOption {
              type = lib.types.nonEmptyListOf (lib.types.enum (builtins.attrNames operationsOf));
              description = "What the application may do with the topic: `read` consumes messages, `write` produces them, and `manage` creates, changes, and deletes the topic.";
            };
            inherit match;
          };
        }
      );
      default = { };
      example = {
        orders.access = [
          "read"
          "write"
        ];
        "audit-" = {
          access = [ "write" ];
          match = "prefix";
        };
      };
      description = "Topics the application may use, by name.";
    };

    consumerGroups = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule { options = { inherit match; }; });
      default = { };
      example = {
        shop = { };
      };
      description = "Consumer groups the application may join, by name (`group.id` in its Kafka settings).";
    };

    transactionalIds = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule { options = { inherit match; }; });
      default = { };
      example = {
        "shop-" = {
          match = "prefix";
        };
      };
      description = "Transactional IDs the application may use, by name (`transactional.id` in its Kafka settings).";
    };

    extraAcls = lib.mkOption {
      type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
      default = [ ];
      example = [
        {
          resource.type = "cluster";
          operations = [ "Describe" ];
        }
      ];
      description = "More entries for `spec.authorization.acls` of the KafkaUser, as they are.";
    };

    quotas = lib.mkOption {
      type = lib.types.submodule {
        options =
          lib.mapAttrs
            (
              _: description:
              lib.mkOption {
                type = lib.types.nullOr lib.types.ints.positive;
                default = null;
                inherit description;
              }
            )
            {
              producerByteRate = "Bytes a second the user may write to each broker.";
              consumerByteRate = "Bytes a second the user may read from each broker.";
              requestPercentage = "Share of each broker's request threads the user may use, in percent of one thread.";
            }
          // {
            controllerMutationRate = lib.mkOption {
              type = lib.types.nullOr lib.types.numbers.positive;
              default = null;
              description = "Partitions a second the user may create or delete.";
            };
          };
      };
      default = { };
      example = {
        producerByteRate = 10485760;
      };
      description = "Limits on what this user may take from each broker (`spec.quotas`). Null means no limit.";
    };
  };

  build =
    {
      self,
      config,
      kafkaCluster,
      password,
      ...
    }:
    let
      kafka =
        if kafkaCluster.out ? crds then
          kafkaCluster.out
        else
          scope.fail {
            dependency = "kafkaCluster";
            message = "The kafkaCluster dependency is not a kafka-cluster instance, so no user operator runs there that could create the user \"${config.user}\".";
            fix = "Set deps.kafkaCluster = ref.<namespace>.<instance> to a packages.experimental.kafka-cluster instance. For a Kafka that Kix does not run, remove this instance and give the application a kix.mkImport with out.bootstrapServers, out.securityProtocol, out.saslMechanism, and out.credentials.";
          };
      kafkaScope = scope.forService kafkaCluster;

      passwordSecret = kix.contracts.secret.helpers.use {
        inherit scope;
        arg = "password";
        dep = password;
        keys = [ "password" ];
      };
      # With a SOPS file Kix decrypts the password itself, so it renders the
      # Secrets in both namespaces. Otherwise the site delivers both.
      sops = passwordSecret.out.sops or null;
      fromSops = sops != null;
      _usernameCheck =
        if fromSops || builtins.elem "username" (passwordSecret.out.keys or [ ]) then
          null
        else
          scope.fail {
            dependency = "password";
            message = "The Secret \"${passwordSecret.out.name}\" (instance ${password._meta.namespaceName}/${password._meta.instanceName}) has no `username` key, and the application reads its username from that Secret.";
            fix = "Put the password in a packages.secret with a SOPS `source`, and Kix adds the username for you. To keep this Secret instead, do both of these: (1) Add the key `username` with the value \"${config.user}\" to the Secret, and add `username` to the `keys` of ${password._meta.namespaceName}/${password._meta.instanceName}. (2) Create a second Secret named \"${passwordName}\" in namespace ${kafkaScope.namespaceName}, with the same password under the key `password`. The Strimzi user operator reads it there.";
          };

      labels = {
        "app.kubernetes.io/name" = "kafka-user";
        "app.kubernetes.io/instance" = name;
      };
      secretMeta = {
        classification = "credential";
        rotationPolicy = "manual";
      };

      quotas = lib.filterAttrs (_: v: v != null) config.quotas;
      always = operations: _: operations;
    in
    builtins.seq _usernameCheck {
      credentials =
        if fromSops then
          scope.mkSecret {
            name = "${name}-credentials";
            keys = [
              "username"
              "password"
            ];
            stringData.username = config.user;
            plainKeys = [ "username" ];
            inherit (sops) source;
            inherit labels;
            meta = secretMeta;
          }
        else
          scope.mkSecretRef {
            name = passwordSecret.out.name;
            keys = [
              "username"
              "password"
            ];
          };

      serverPassword =
        if fromSops then
          kafkaScope.mkSecret {
            name = passwordName;
            keys = [ "password" ];
            inherit (sops) source;
            inherit labels;
            meta = secretMeta;
          }
        else
          kafkaScope.mkSecretRef {
            name = passwordName;
            keys = [ "password" ];
          };

      # Named after the user it creates, as Strimzi requires, so two instances
      # with one user on this Kafka fail the build.
      user = kafkaScope.mkCR kafka.crds.KafkaUser {
        name = config.user;
        labels = labels // {
          "strimzi.io/cluster" = kafka.clusterName;
        };
        spec = {
          authentication = {
            type = "scram-sha-512";
            password.valueFrom.secretKeyRef = {
              inherit (self.serverPassword.out) name;
              key = "password";
            };
          };
          authorization = {
            type = "simple";
            acls =
              aclsOf "topic" (t: lib.unique (lib.concatMap (a: operationsOf.${a}) t.access)) config.topics
              ++ aclsOf "group" (always [ "Read" ]) config.consumerGroups
              ++ aclsOf "transactionalId" (always [ "Write" ]) config.transactionalIds
              ++ config.extraAcls;
          };
        }
        // lib.optionalAttrs (quotas != { }) { inherit quotas; }
        # The user operator does not watch the password's Secret. This changes
        # the KafkaUser with the password, so the operator acts at once and the
        # deploy waits for it. Strimzi copies the annotation to the Secret it
        # writes for the user.
        // lib.optionalAttrs fromSops {
          template.secret.metadata.annotations."kafka-user-password-source" = sops.digest;
        };
      };

      root = {
        resource = self.credentials;
        # The login works once the user operator has created the user, which is
        # later than the Secret exists.
        requires = [ self.user ];
        out = contract.check scope {
          bootstrapServers = map (scope.augmentEdge [ self.user ]) kafka.bootstrapServers;
          securityProtocol = "SASL_SSL";
          saslMechanism = "SCRAM-SHA-512";
          credentials = self.credentials;
          inherit (kafka) caCertificate version;
        };
      };
    };
}
