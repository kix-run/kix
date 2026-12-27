# Define the SMTP contract for `smtp` dependencies (`kix.contracts.smtp`),
# the consumer helpers that read it, and the shared `mail` option set
# (`kix.contracts.smtp.options`).
#
# An `smtp` instance is one application's way to send mail: a server, and
# the login the application uses there. A server outside the cluster is a
# `kix.mkImport`. Without a login, one import serves every namespace. With a
# login, `out.credentials` names a secret, and a pod reads Secrets only from
# its own namespace, so each namespace gets its own import (a Nix `let` can
# share the common settings).
{
  lib,
  mkContract,
  credentialsField,
  operandPolicy,
  ...
}:
let
  inherit (import ../../lib/core/error.nix { inherit lib; }) failOf;

  tlsModes = [
    "starttls"
    "implicit"
    "none"
  ];

  isPortText = v: builtins.isString v && builtins.match "[0-9]+" v != null;
  isPort =
    v:
    let
      n =
        if builtins.isInt v then
          v
        else if isPortText v then
          lib.toInt v
        else
          0;
    in
    n >= 1 && n <= 65535;

  isAddress = v: builtins.isString v && builtins.match "[^@[:space:]]+@[^@[:space:]]+" v != null;

  fields = {
    host = {
      required = true;
      shape = "the server's hostname or IP address";
      test = v: builtins.isString v && builtins.match "[^[:space:]:/]+" v != null;
    };
    # A string keeps the string context an in-cluster provider attaches,
    # which is how Kix derives the network edge to it.
    port = {
      required = true;
      shape = "the server's port, as a string or an integer from 1 to 65535";
      test = isPort;
    };
    tls = {
      required = true;
      shape = "one of ${lib.concatMapStringsSep ", " builtins.toJSON tlsModes}";
      test = v: builtins.elem v tlsModes;
    };
    credentials = credentialsField {
      keys = [
        "username"
        "password"
      ];
      required = false;
    };
    from = {
      required = false;
      shape = "the default sender address, such as \"noreply@example.org\", or null";
      test = v: v == null || isAddress v;
    };
    external = {
      required = false;
      shape = "true when the server is outside the cluster, false when it runs in it";
      test = builtins.isBool;
    };
    # Off by default, because it needs a setting on every node.
    egress = {
      required = false;
      shape = "\"port\" to let applications reach any address on the server's port, or \"host\" for the server alone";
      test =
        v:
        builtins.elem v [
          "port"
          "host"
        ];
    };
  };

  contract = mkContract {
    name = "SMTP";
    alias = "smtp";
    remedyNoun = "SMTP server";
    inherit fields;

    helpers = {
      # Validate the dependency `smtp`, which the package takes as
      # `deps.<arg>`, and return its connection details, or null when no
      # server is wired. `from` is the server's `out.from` or null. For an
      # application that keeps its sender elsewhere, such as Keycloak's
      # realms.
      inherit server;

      # Validate the dependency `smtp`, which the package takes as
      # `deps.<arg>`, and return its settings with a sender, or null when no
      # server is wired. `from` is the instance's `mail.from`, which
      # replaces the server's `out.from`.
      settings =
        {
          scope ? null,
          smtp,
          from ? null,
          arg ? "smtp",
        }:
        let
          scopeFail = failOf "contracts.smtp.helpers.settings" scope;
          found = server { inherit scope smtp arg; };
          sender = if from != null then from else found.from;
        in
        if builtins.seq scopeFail found == null then
          null
        else if sender == null then
          scopeFail {
            dependency = arg;
            message = "No sender address is set in `mail.from` on this instance or in `out.from` on deps.${arg}.";
            fix = "Set `mail.from` on this instance, such as `mail.from = \"noreply@example.org\";`, or set `out.from` on the instance that deps.${arg} points at.";
          }
        else
          found // { from = sender; };

      # Build a network policy that lets the pods `selector` matches reach an
      # external server on its port, or return null for a server in the
      # cluster. The rule allows any address on that port, or, when the
      # server's `out` has `egress = "host"`, the addresses of its host name.
      egressPolicy =
        {
          scope,
          name,
          selector,
          smtp,
        }:
        if smtp == null || !smtp.external then
          null
        else
          operandPolicy (
            {
              inherit scope name selector;
              # The pods are the caller's own workload, which has a pod
              # template in the build.
              operandOf = null;
            }
            // (
              if smtp.egress == "host" then
                {
                  egress =
                    (scope.networkPolicyEnforcer.netpol.translateIntentRules {
                      intents.mail.egress = [
                        {
                          to = "hosts";
                          hosts = [ smtp.host ];
                          ports = [
                            {
                              port = smtp.portNumber;
                              protocol = "TCP";
                            }
                          ];
                        }
                      ];
                    }).egressRules;
                }
              else
                { worldPorts = [ smtp.portNumber ]; }
            )
          );

      # Build the `mail` option set for a package that takes `smtp`.
    };

    options = {
      from = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[^@[:space:]]+@[^@[:space:]]+");
        default = null;
        example = "vault@example.org";
        description = "Sender address for this instance's mail. Null uses the `smtp` instance's `out.from`.";
      };
    };
  };

  # A server without `external = false` counts as outside the cluster, so
  # `tls = "none"` is refused there: the password and the mail would cross
  # the internet in clear text. The errors name the consumer in `scope`.
  server =
    {
      scope ? null,
      smtp,
      arg ? "smtp",
    }:
    let
      scopeFail = failOf "contracts.smtp.helpers.server" scope;
    in
    if builtins.seq scopeFail smtp == null then
      null
    else
      let
        out = (contract.requireAs arg scope smtp).out;
        external = out.external or true;
        egress = out.egress or "port";
        isIp = builtins.match "[0-9.]+" out.host != null;
      in
      if out.tls == "none" && external then
        scopeFail {
          dependency = arg;
          message = "deps.${arg} has `out.tls = \"none\"`, but a server outside the cluster must use TLS. Kix treats a server as outside the cluster unless its `out` sets `external = false`.";
          fix = "Set `out.tls` to \"starttls\" (usually port 587) or \"implicit\" (usually port 465) on the instance that deps.${arg} points at. If that server runs in this cluster, set `out.external = false` there instead.";
        }
      else if egress == "host" && (isIp || !external) then
        scopeFail {
          dependency = arg;
          message = "deps.${arg} has `out.egress = \"host\"`, but ${
            if isIp then
              "`out.host` is the IP address ${out.host}"
            else
              "`out.external = false` says that the server runs in the cluster"
          }. The network policy finds the address of a server outside the cluster by its DNS name.";
          fix = "Remove `out.egress` from the instance that deps.${arg} points at${lib.optionalString isIp ", or set `out.host` to the server's DNS name"}.";
        }
      else
        {
          inherit (out) host tls;
          inherit external egress;
          port = toString out.port;
          portNumber = if builtins.isInt out.port then out.port else lib.toInt out.port;
          from = out.from or null;
          credentials = out.credentials or null;
        };
in
contract
