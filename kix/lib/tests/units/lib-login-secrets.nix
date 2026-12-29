# Tests for `kix.loginSecrets` (vocab/login-secrets.nix). The units of the
# packages that use it check the rendered objects.
{ lib, kixlib, ... }:

let
  scopeOf = namespaceName: {
    instanceName = "app-db";
    inherit namespaceName;
    fail = e: throw e.message;
    mkSecret = args: args // { rendered = true; };
    mkSecretRef = args: args // { rendered = false; };
  };
  login = loginIn (scopeOf "apps");
  loginIn =
    scope: out: serverSecret:
    kixlib.loginSecrets {
      inherit scope;
      serverScope = scopeOf "data";
      password = {
        out = {
          name = "app-password";
          keyRef = _: { };
          envFrom = { };
          mkEnv = _: [ ];
          volume = _: { };
        }
        // out;
      };
      user = "app";
      labels.app = "db";
      values.host = "db.data.svc";
      serverSecret = {
        name = "app-db-role";
        readBy = "The operator";
      }
      // serverSecret;
    };
  source = ./lib-login-secrets.nix;
  fromSops = login {
    keys = [ "password" ];
    sops = {
      inherit source;
      digest = "abc";
    };
  };
  opaque = fromSops { labels.watch = ""; };
  basicAuth = fromSops { type = "kubernetes.io/basic-auth"; };
  byUser = login {
    keys = [
      "username"
      "password"
    ];
  } { };
  withoutUsername = login { keys = [ "password" ]; } { };
  # Return the advice of the refusal. `fail` returns a Secret whose name is
  # the text, which `credentials` then takes.
  adviceFor =
    serverSecret:
    (loginIn (scopeOf "apps" // { fail = e: { out.name = e.fix; }; }) {
      keys = [ "password" ];
    } serverSecret).credentials.name;
  advice = {
    basicAuth = adviceFor { type = "kubernetes.io/basic-auth"; };
    label = adviceFor { labels.watch = "on"; };
  };
in
{
  # Both Secrets come from one file, and neither holds the password in the
  # manifest.
  login-secrets-from-sops =
    (
      opaque.credentials.rendered
      && opaque.credentials.name == "app-db-credentials"
      && opaque.credentials.source == source
      &&
        opaque.credentials.stringData == {
          username = "app";
          host = "db.data.svc";
        }
      && opaque.serverPassword.rendered
      && opaque.serverPassword.source == source
      && opaque.serverPassword.keys == [ "password" ]
      && opaque.serverPassword.stringData == { }
      &&
        opaque.serverPassword.labels == {
          app = "db";
          watch = "";
        }
      && basicAuth.serverPassword.stringData == { username = "app"; }
      && opaque.sops.digest == "abc"
    )
    || throw "loginSecrets from SOPS: ${
      builtins.toJSON (
        map (s: removeAttrs s [ "source" ]) [
          opaque.credentials
          opaque.serverPassword
          basicAuth.serverPassword
        ]
      )
    }";

  # The user writes both Secrets, and the application's one is the dependency.
  login-secrets-from-the-user =
    (
      !byUser.credentials.rendered
      && byUser.credentials.name == "app-password"
      && !byUser.serverPassword.rendered
      && byUser.serverPassword.name == "app-db-role"
      && byUser.sops == null
      && !(builtins.tryEval withoutUsername.credentials).success
      && lib.hasInfix "Secret named \"app-db-role\" in namespace data, of type kubernetes.io/basic-auth, with the key `username` set to \"app\"" advice.basicAuth
      && lib.hasInfix "under the key `password` and the label watch: \"on\"" advice.label
    )
    || throw "loginSecrets from the user: ${
      builtins.toJSON {
        inherit (byUser) credentials serverPassword;
        inherit advice;
        refused = !(builtins.tryEval withoutUsername.credentials).success;
      }
    }";
}
