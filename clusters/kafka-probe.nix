# clusters/kafka-probe.nix: a Job that uses a `kafka` dependency through the real
# path, for test clusters. It writes one message to the topic of its
# `kafkaTopic` dependency and reads it back in the consumer group `probe`. Then it
# expects Kafka to refuse a message to the topic `forbidden` and a wrong password.
#
#   probe.package = import ./kafka-probe.nix;

{ scope, kix, ... }:
let
  contract = kix.contracts.experimental.kafka;
  script = ''
    set -euo pipefail
    cd /tmp

    # settings <file> <sasl.jaas.config>
    settings() {
      {
        echo "security.protocol=$SECURITY_PROTOCOL"
        echo "sasl.mechanism=$SASL_MECHANISM"
        echo "sasl.jaas.config=$2"
        echo "ssl.truststore.type=PEM"
        echo "ssl.truststore.location=/probe/ca.crt"
        echo "default.api.timeout.ms=20000"
        echo "request.timeout.ms=15000"
        echo "max.block.ms=20000"
      } > "$1"
    }
    settings good "$JAAS_CONFIG"
    settings bad "$(echo "$JAAS_CONFIG" | sed 's/password="/password="wrong-/')"

    # send <settings> <topic>
    send() {
      /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server "$BOOTSTRAP_SERVERS" \
        --command-config "$1" --topic "$2" --request-required-acks all 2>&1
    }

    marker="kix probe $(date +%s%N)"
    echo "$marker" | send good "$TOPIC"
    /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server "$BOOTSTRAP_SERVERS" \
      --command-config good --topic "$TOPIC" --group probe --from-beginning \
      --timeout-ms 30000 > received || true
    grep -qxF "$marker" received
    echo "wrote and read back a message on $TOPIC"

    # The producer reports a refused message in its output, and some versions
    # still exit 0.
    echo no | send good forbidden > refused || true
    grep -Eq "TopicAuthorizationException|Not authorized" refused
    echo "a message to another topic was refused"

    echo no | send bad "$TOPIC" > refused || true
    grep -q "SaslAuthenticationException" refused
    echo "a wrong password was refused"
  '';
in
{
  meta = {
    description = "Job that writes and reads a Kafka topic through its kafka dependency";
    owner = "app-team";
  };
  deps.kafka.assertions = contract.assertions;
  build =
    {
      self,
      kafka,
      kafkaTopic,
      ...
    }:
    let
      login = contract.helpers.login {
        inherit scope;
        dep = kafka;
        mechanisms = [ "SCRAM-SHA-512" ];
      };
    in
    {
      files = scope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${scope.instanceName}-files";
        data = {
          "probe.sh" = script;
          "ca.crt" = kafka.out.caCertificate;
        };
      };
      job =
        {
          name = "${scope.instanceName}-probe";
          labels = scope.selectorLabels;
          spec = {
            backoffLimit = 3;
            template.metadata.labels = scope.selectorLabels;
            template.spec = {
              restartPolicy = "Never";
              automountServiceAccountToken = false;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 1001;
                runAsGroup = 1001;
                fsGroup = 1001;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "probe";
                  image = "quay.io/strimzi/kafka:1.4.0-kafka-4.4.0@sha256:701c73e93a5f3b0036b1007332eaa7a333aa164be9e623297062f9b3fda010a0";
                  command = [
                    "/bin/bash"
                    "/probe/probe.sh"
                  ];
                  env = kix.mkEnvVars {
                    BOOTSTRAP_SERVERS = builtins.concatStringsSep "," kafka.out.bootstrapServers;
                    SECURITY_PROTOCOL = kafka.out.securityProtocol;
                    SASL_MECHANISM = login.mechanism;
                    KAFKA_USERNAME = login.credentials.out.keyRef "username";
                    KAFKA_PASSWORD = login.credentials.out.keyRef "password";
                    JAAS_CONFIG = contract.helpers.jaasConfig {
                      dep = kafka;
                      usernameVar = "KAFKA_USERNAME";
                      passwordVar = "KAFKA_PASSWORD";
                    };
                    TOPIC = kafkaTopic.out.name;
                    KAFKA_HEAP_OPTS = "-Xmx256m";
                    LOG_DIR = "/tmp";
                  };
                  resources = {
                    requests = {
                      cpu = "100m";
                      memory = "256Mi";
                    };
                    limits = {
                      cpu = "1";
                      memory = "512Mi";
                    };
                  };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    readOnlyRootFilesystem = true;
                  };
                }
              ];
            };
          };
        }
        |> kix.withMounts [
          (kix.mount.configMap self.files {
            mountPath = "/probe";
            readOnly = true;
          })
          (kix.mount.emptyDir {
            name = "tmp";
            mountPath = "/tmp";
            sizeLimit = "64Mi";
          })
        ]
        |> scope.mkJob;
      root = self.job;
    };
}
