# Define the Kafka contract for packages that give an application a login on an
# Apache Kafka cluster (`kix.contracts.experimental.kafka`). kafka-user provides
# it. A `kix.mkImport` can stand in for a Kafka that Kix does not run, such as
# Amazon MSK or Confluent Cloud. Consumers take it as their `kafka` dependency.
#
# The fields carry the names and values of Kafka's own client settings, so a
# consumer passes them on as they are.
{
  lib,
  mkContract,
  credentialsField,
  ...
}:
let
  isServer = v: builtins.isString v && builtins.match "[^:/, ]+:[0-9]+" v != null;

  protocols = [
    "SASL_SSL"
    "SASL_PLAINTEXT"
    "SSL"
    "PLAINTEXT"
  ];
  mechanisms = [
    "SCRAM-SHA-512"
    "SCRAM-SHA-256"
    "PLAIN"
  ];

  usesLogin = out: lib.hasPrefix "SASL_" (out.securityProtocol or "");
  inherit (import ../../lib/core/error.nix { inherit lib; }) failOf;

  fields = {
    bootstrapServers = {
      required = true;
      shape = "a list of at least one address that clients connect to first, each as \"<host>:<port>\"";
      test = v: builtins.isList v && v != [ ] && builtins.all isServer v;
    };
    # Without it a consumer would have to guess whether to use TLS.
    securityProtocol = {
      required = true;
      shape = "Kafka's security.protocol: ${lib.concatMapStringsSep ", " (p: "\"${p}\"") protocols}";
      test = v: builtins.elem v protocols;
    };
    saslMechanism = {
      required = false;
      shape = "null, or Kafka's sasl.mechanism: ${
        lib.concatMapStringsSep ", " (m: "\"${m}\"") mechanisms
      }";
      test = v: v == null || builtins.elem v mechanisms;
    };
    credentials =
      let
        login = credentialsField {
          keys = [
            "username"
            "password"
          ];
          required = false;
        };
      in
      login
      // {
        shape = "null, or ${login.shape}";
        test = v: v == null || login.test v;
      };
    # Null when a public CA signed the servers' certificates. The text can hold
    # several certificates while a CA is being replaced.
    caCertificate = {
      required = false;
      shape = "null, or the certificates of the CA that signed the servers' certificates, as PEM text";
      test = v: v == null || builtins.isString v && lib.hasInfix "-----BEGIN CERTIFICATE-----" v;
    };
    # Null when the provider does not know it.
    version = {
      required = false;
      shape = "null, or the Kafka version as a string such as \"4.4.0\"";
      test = v: v == null || builtins.isString v;
    };
  };
in
mkContract {
  name = "Kafka";
  alias = "kafka";
  remedyNoun = "Kafka login";
  inherit fields;

  extraProblems =
    out:
    lib.optionals (usesLogin out) (
      lib.optional (
        (out.saslMechanism or null) == null
      ) "saslMechanism is missing, and securityProtocol \"${out.securityProtocol}\" needs it"
      ++ lib.optional (
        (out.credentials or null) == null
      ) "credentials is missing, and securityProtocol \"${out.securityProtocol}\" needs it"
    );

  helpers = {
    # Return the login of `dep` as `{ mechanism; credentials; }`, or null when
    # clients do not log in. `mechanisms` lists what the application supports, and
    # another one fails the build. Read the login through this, so that a kind of
    # login this contract does not have yet cannot reach an application that does
    # not know it.
    login =
      {
        scope ? null,
        arg ? "kafka",
        dep,
        mechanisms,
      }:
      let
        mechanism = dep.out.saslMechanism or null;
      in
      if !(usesLogin dep.out) then
        null
      else if !(builtins.elem mechanism mechanisms) then
        failOf "contracts.experimental.kafka.helpers.login" scope {
          dependency = arg;
          message = "deps.${arg} logs in with ${toString mechanism}, and this application supports only ${lib.concatStringsSep ", " mechanisms}.";
          fix = "Set deps.${arg} to a Kafka login that uses ${lib.concatStringsSep " or " mechanisms}.";
        }
      else
        {
          inherit mechanism;
          inherit (dep.out) credentials;
        };

    # Return the value of Kafka's `sasl.jaas.config` for a Java client of `dep`,
    # or null when clients do not log in. It takes the username and password from
    # the environment variables `usernameVar` and `passwordVar`, through
    # Kubernetes' $(NAME) syntax, so use it in a container's `env` beside them.
    # A password with a quote or a backslash breaks it.
    jaasConfig =
      {
        dep,
        usernameVar,
        passwordVar,
      }:
      let
        module =
          if dep.out.saslMechanism == "PLAIN" then
            "org.apache.kafka.common.security.plain.PlainLoginModule"
          else
            "org.apache.kafka.common.security.scram.ScramLoginModule";
      in
      if usesLogin dep.out then
        "${module} required username=\"$(${usernameVar})\" password=\"$(${passwordVar})\";"
      else
        null;
  };
}
