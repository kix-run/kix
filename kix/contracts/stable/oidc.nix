# Define the OpenID Connect client contract for `oidc` dependencies
# (`kix.contracts.oidc`), the helper consumers call on it, and the `oidc`
# option set a consumer adds to its options.
#
# An `oidc` instance is one application's client at an identity provider:
# the issuer, the endpoints, and the client id and secret. Two kinds of
# instance answer it:
# - an `oidc-client` instance, which pairs a provider that serves several
#   realms (`kix.contracts.experimental.oidcProvider`, such as keycloak) with a realm and
#   the client's secret;
# - a `kix.mkImport` in the application's namespace whose out sets
#   `issuerUrl` and `credentials = ref.<namespace>.<secret>`.
# Single sign-on is on when the application has an `oidc` dependency.
{
  lib,
  mkContract,
  credentialsField,
  endpoints,
  operandPolicy,
  ...
}:
let
  inherit (import ../../lib/core/error.nix { inherit lib; }) failOf;

  isUrl = v: builtins.isString v && builtins.match "https?://[^/]+(/.*)?" v != null;

  endpointKeys = [
    "authorizationUrl"
    "tokenUrl"
    "userinfoUrl"
  ];

  fields = {
    # Expected `iss` claim in ID tokens and base URL for
    # `/.well-known/openid-configuration` discovery.
    issuerUrl = {
      required = true;
      shape = "the issuer URL (scheme://host/path)";
      test = isUrl;
    };
    # Explicit OAuth endpoints for applications that do not use OIDC
    # discovery. Browsers open `authorizationUrl`, so it must be public. The
    # application dials `tokenUrl` and `userinfoUrl`.
    endpoints = {
      required = false;
      shape = "{ ${lib.concatStringsSep "; " endpointKeys}; }, each a URL";
      test = e: builtins.isAttrs e && lib.all (k: isUrl (e.${k} or null)) endpointKeys;
    };
    credentials = credentialsField {
      keys = [
        "clientId"
        "clientSecret"
      ];
    };
  };

  contract = mkContract {
    name = "OIDC client";
    alias = "oidc";
    remedyNoun = "OIDC client";
    inherit fields;

    helpers = {
      inherit endpointKeys;

      # Validate the dependency `oidc`, which the package takes as
      # `deps.<arg>`, and return `{ issuerUrl; endpoints; credentials; }`, or
      # null when none is wired. `endpoints` throws when read on a client
      # that publishes none. Errors name the dependency `arg`.
      client =
        {
          scope ? null,
          oidc,
          arg ? "oidc",
          options ? null,
        }:
        let
          scopeFail = failOf "contracts.oidc.helpers.client" scope;
        in
        builtins.seq scopeFail (
          if options != null then
            removedOptionsArgError scopeFail
          else if oidc == null then
            null
          else
            let
              out = (contract.requireAs arg scope oidc).out;
            in
            {
              inherit (out) issuerUrl credentials;
              endpoints =
                out.endpoints or (scopeFail {
                  dependency = arg;
                  message = "deps.${arg} does not set `out.endpoints`, and this package needs the provider's authorization, token, and userinfo URLs from it.";
                  fix = "If deps.${arg} is a kix.mkImport, add `out.endpoints = { authorizationUrl = \"...\"; tokenUrl = \"...\"; userinfoUrl = \"...\"; };` to it, with the `authorization_endpoint`, `token_endpoint`, and `userinfo_endpoint` values from ${lib.removeSuffix "/" out.issuerUrl}/.well-known/openid-configuration. If the provider is a Keycloak instance in this cluster, point deps.${arg} at a `packages.experimental.oidc-client` instance, which sets `out.endpoints` itself.";
                });
            }
        );

      # Build a network policy that lets the pods `selector` matches reach the
      # provider outside the cluster, or return null without a `client` (from
      # `helpers.client`). It opens the port of the issuer's address on every
      # host, because a provider can serve its other addresses, such as the one
      # for tokens, on another host.
      egressPolicy =
        {
          scope,
          name,
          selector,
          client,
        }:
        if client == null then
          null
        else
          operandPolicy {
            inherit scope name selector;
            # The pods are the caller's own workload, which has a pod
            # template in the build.
            operandOf = null;
            outside = [ ((endpoints.parseUrl client.issuerUrl).port or 443) ];
          };
    };

    # Build the `oidc` option set for a consumer package. Pass `autoLogin =
    # null` when the application has no setting to bypass its login page.
    options =
      {
        scopes,
        autoLogin ? null,
      }:
      {
        scopes = lib.mkOption {
          type =
            lib.types.addCheck (lib.types.listOf (lib.types.strMatching "[^[:space:],]+")) (
              builtins.elem "openid"
            )
            // {
              description = "list of scopes without spaces or commas that includes \"openid\"";
            };
          default = scopes;
          description = "OAuth scopes the application requests. OpenID Connect needs `openid`, so a list without it is refused.";
        };
      }
      // lib.optionalAttrs (autoLogin != null) {
        autoLogin = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Send users straight to the provider instead of showing the application's login page (${autoLogin}).";
        };
      };
  };

  # Refuse the `options` argument, which the helper no longer reads.
  removedOptionsArgError =
    scopeFail:
    scopeFail {
      id = "K6136";
      message = "`kix.contracts.oidc.helpers.client` no longer takes `options`, but this call passes it.";
      fix = "Remove the `options` argument, such as `options = config.oidc;`, from this `kix.contracts.oidc.helpers.client` call.";
    };
in
contract
