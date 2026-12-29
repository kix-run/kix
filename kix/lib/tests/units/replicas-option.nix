# Tests for the `replicas` option of echo-server and dns-exporter: the
# value reaches the Deployment, zero is refused, and the removed name
# `replicaCount` fails with a message that names `replicas`.

{
  mkCluster,
  manifests,
  ofKind,
  evalFails,
  failedMessages,
  ...
}:

let
  packages = {
    echo-server = import ../../../packages/stable/echo-server;
    dns-exporter = import ../../../packages/experimental/dns-exporter;
  };

  withConfig =
    package: config:
    mkCluster [
      {
        instances.demo.app = {
          inherit package config;
        };
      }
    ];

  replicasOf = ms: map (d: d.spec.replicas) (ofKind "Deployment" ms);

  messagesOf =
    package: config:
    failedMessages {
      inherit package config;
      instanceName = "app";
      namespaceName = "demo";
    };

  check =
    name: package:
    let
      renamed = messagesOf package { replicaCount = 2; };
    in
    (
      replicasOf (manifests (withConfig package { replicas = 3; })) == [ 3 ]
      && evalFails (withConfig package { replicas = 0; })
      && evalFails (withConfig package { replicaCount = 2; })
      && renamed == [ "replicaCount was renamed to replicas. Set config.replicas instead." ]
      && messagesOf package { } == [ ]
    )
    || throw "${name} replicas: ${builtins.toJSON { inherit renamed; }}";
in
{
  replicas-option-echo-server = check "echo-server" packages.echo-server;
  replicas-option-dns-exporter = check "dns-exporter" packages.dns-exporter;
}
